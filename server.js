'use strict';
const path = require('path');
const fs = require('fs');
const http = require('http');
const crypto = require('crypto');
const express = require('express');
const helmet = require('helmet');
const compression = require('compression');
const rateLimit = require('express-rate-limit');
const bcrypt = require('bcryptjs');
const jwt = require('jsonwebtoken');
const Database = require('better-sqlite3');
const multer = require('multer');
const { Server } = require('socket.io');

const ROOT = __dirname;
const DATA = process.env.DATA_DIR || path.join(ROOT, '.data');
fs.mkdirSync(DATA, { recursive: true });
const PORT = Number(process.env.PORT || 3000);
const HOST = process.env.HOST || '0.0.0.0';
const SECRET = process.env.JWT_SECRET || (process.env.NODE_ENV === 'production' ? null : 'dev-only-change-this-secret-for-local-development');
if (!SECRET || SECRET.length < 32) throw new Error('Set JWT_SECRET to a random string of at least 32 characters.');
const db = new Database(path.join(DATA, 'messenger.sqlite'));
db.pragma('journal_mode = WAL');
db.pragma('foreign_keys = ON');
db.exec(`
CREATE TABLE IF NOT EXISTS users(id TEXT PRIMARY KEY, username TEXT UNIQUE NOT NULL COLLATE NOCASE, display_name TEXT NOT NULL, password_hash TEXT NOT NULL, avatar TEXT, created_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS conversations(id TEXT PRIMARY KEY, created_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS members(conversation_id TEXT NOT NULL REFERENCES conversations(id), user_id TEXT NOT NULL REFERENCES users(id), PRIMARY KEY(conversation_id,user_id));
CREATE TABLE IF NOT EXISTS messages(id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id), sender_id TEXT NOT NULL REFERENCES users(id), type TEXT NOT NULL, body TEXT, file_url TEXT, duration REAL, created_at TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS messages_conversation_time ON messages(conversation_id, created_at);
CREATE TABLE IF NOT EXISTS reads(user_id TEXT NOT NULL, conversation_id TEXT NOT NULL, last_read_at TEXT NOT NULL, PRIMARY KEY(user_id,conversation_id));
CREATE TABLE IF NOT EXISTS group_profiles(conversation_id TEXT PRIMARY KEY REFERENCES conversations(id) ON DELETE CASCADE, description TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL);\nCREATE TABLE IF NOT EXISTS channels(id TEXT PRIMARY KEY, username TEXT UNIQUE COLLATE NOCASE, title TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', owner_id TEXT NOT NULL REFERENCES users(id), is_public INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS channel_members(channel_id TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, role TEXT NOT NULL DEFAULT 'subscriber', joined_at TEXT NOT NULL, PRIMARY KEY(channel_id,user_id));
CREATE TABLE IF NOT EXISTS channel_messages(id TEXT PRIMARY KEY, channel_id TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE, sender_id TEXT NOT NULL REFERENCES users(id), body TEXT NOT NULL, created_at TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS channel_messages_time ON channel_messages(channel_id,created_at);
CREATE TABLE IF NOT EXISTS network_peers(url TEXT PRIMARY KEY, node_id TEXT, last_seen TEXT, status TEXT NOT NULL DEFAULT 'unknown');
CREATE TABLE IF NOT EXISTS remote_accounts(node_url TEXT NOT NULL, remote_id TEXT NOT NULL, username TEXT NOT NULL, display_name TEXT NOT NULL, shadow_user_id TEXT NOT NULL UNIQUE REFERENCES users(id), PRIMARY KEY(node_url,remote_id));
CREATE TABLE IF NOT EXISTS federation_outbox(id TEXT PRIMARY KEY, node_url TEXT NOT NULL, pathname TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0);
`);
if (!db.prepare('PRAGMA table_info(users)').all().some(c => c.name === 'phone')) db.exec('ALTER TABLE users ADD COLUMN phone TEXT');
if (!db.prepare('PRAGMA table_info(conversations)').all().some(c => c.name === 'kind')) db.exec("ALTER TABLE conversations ADD COLUMN kind TEXT NOT NULL DEFAULT 'direct'");
if (!db.prepare('PRAGMA table_info(conversations)').all().some(c => c.name === 'title')) db.exec('ALTER TABLE conversations ADD COLUMN title TEXT');
if (!db.prepare('PRAGMA table_info(conversations)').all().some(c => c.name === 'owner_id')) db.exec('ALTER TABLE conversations ADD COLUMN owner_id TEXT');
if (!db.prepare('PRAGMA table_info(conversations)').all().some(c => c.name === 'remote_node_url')) db.exec('ALTER TABLE conversations ADD COLUMN remote_node_url TEXT');
if (!db.prepare('PRAGMA table_info(conversations)').all().some(c => c.name === 'remote_peer_id')) db.exec('ALTER TABLE conversations ADD COLUMN remote_peer_id TEXT');
if (!db.prepare('PRAGMA table_info(conversations)').all().some(c => c.name === 'remote_conversation_id')) db.exec('ALTER TABLE conversations ADD COLUMN remote_conversation_id TEXT');
db.exec('CREATE UNIQUE INDEX IF NOT EXISTS users_phone_unique ON users(phone) WHERE phone IS NOT NULL; DROP TABLE IF EXISTS phone_codes;');
const app = express();
app.disable('x-powered-by');
app.use(helmet({ contentSecurityPolicy: false, crossOriginEmbedderPolicy: false }));
app.use(compression());
app.use(express.json({ limit: '32kb' }));
app.use('/api/', rateLimit({ windowMs: 60_000, limit: 120, standardHeaders: true, legacyHeaders: false }));
// Native clients only. The HTTP server exposes API endpoints, not a browser messenger.
app.get('/health',(req,res)=>res.json({ok:true,service:'nifort-api'}));
app.get('/federation/v1/hello',(req,res)=>res.json({protocol:'nifort-federation/1',nodeId:NODE_ID,nodeUrl:NODE_URL||null}));
app.post('/federation/v1/messages',requireFederation,(req,res)=>{
 const fromNode=String(req.body.fromNodeUrl||'').replace(/\/$/,'');
 const fromUser=req.body.fromUser||{}, message=req.body.message||{};
 const toUserId=String(req.body.toUserId||''), conversationId=String(req.body.conversationId||'');
 if(!PEER_URLS.includes(fromNode)||!fromUser.id||!fromUser.username||!toUserId||!conversationId) return res.status(403).json({error:'Unknown federation peer or invalid envelope'});
 if(message.type!=='text'||typeof message.body!=='string'||!message.body.trim()) return res.status(400).json({error:'Federated v1 currently accepts text messages only'});
 const recipient=db.prepare('SELECT id FROM users WHERE id=?').get(toUserId);
 if(!recipient) return res.status(404).json({error:'Recipient not found on this node'});
 const shadow=shadowAccount(fromNode,fromUser);
 let conversation=db.prepare('SELECT * FROM conversations WHERE remote_node_url=? AND remote_conversation_id=?').get(fromNode,conversationId);
 if(!conversation) {
  const possibleLocal=db.prepare('SELECT * FROM conversations WHERE id=?').get(conversationId);
  if(possibleLocal) {
   if(possibleLocal.remote_node_url!==fromNode||!isMember(conversationId,toUserId)) return res.status(403).json({error:'Conversation binding mismatch'});
   conversation=possibleLocal;
  } else {
   const localConversationId=uid(),ts=now();
   db.prepare("INSERT INTO conversations(id,created_at,kind,remote_node_url,remote_peer_id,remote_conversation_id) VALUES(?,?,'direct',?,?,?)").run(localConversationId,ts,fromNode,fromUser.id,conversationId);
   db.prepare('INSERT INTO members(conversation_id,user_id) VALUES(?,?)').run(localConversationId,toUserId);
   db.prepare('INSERT INTO members(conversation_id,user_id) VALUES(?,?)').run(localConversationId,shadow.id);
   conversation={id:localConversationId};
  }
 } else if(!isMember(conversation.id,toUserId)) return res.status(403).json({error:'Conversation membership mismatch'});
 const m={id:String(message.id||uid()),conversation_id:conversation.id,sender_id:shadow.id,type:'text',body:String(message.body).slice(0,4000),file_url:null,duration:0,created_at:String(message.createdAt||now())};
 db.prepare('INSERT OR IGNORE INTO messages(id,conversation_id,sender_id,type,body,file_url,duration,created_at) VALUES(@id,@conversation_id,@sender_id,@type,@body,@file_url,@duration,@created_at)').run(m);
 const out=formatMessage({...m,username:shadow.username,display_name:shadow.display_name});
 io.to('conversation:'+conversation.id).emit('message:new',out);
 io.to('user:'+toUserId).emit('conversation:update',{conversationId:conversation.id,message:out});
 res.status(202).json({ok:true,conversationId:conversation.id});
});
app.get('/federation/v1/users/search',requireFederation,(req,res)=>{
 const q=String(req.query.q||'').trim().replace(/^@/,'').slice(0,30);
 if(q.length<2) return res.json({users:[]});
 const users=db.prepare("SELECT id,username,display_name,avatar FROM users WHERE username LIKE ? OR display_name LIKE ? LIMIT 25").all('%'+q+'%','%'+q+'%');
 res.json({users:users.map(u=>({id:u.id,username:u.username,displayName:u.display_name,avatar:u.avatar,nodeId:NODE_ID,nodeUrl:NODE_URL||null}))});
});
app.get('/api/network/status',auth,(req,res)=>{
 const peers=db.prepare('SELECT url,node_id,last_seen,status FROM network_peers ORDER BY url').all();
 res.json({node:{id:NODE_ID,url:NODE_URL||null,protocol:'nifort-federation/1'},federationEnabled:Boolean(FEDERATION_SECRET),peers});
});
const server = http.createServer(app);
const io = new Server(server, { cors: { origin: false }, maxHttpBufferSize: 1e6 });
const uid = () => crypto.randomUUID();
const now = () => new Date().toISOString();
const nodeIdFile = path.join(DATA, 'node.id');
const NODE_ID = fs.existsSync(nodeIdFile) ? fs.readFileSync(nodeIdFile,'utf8').trim() : uid();
if (!fs.existsSync(nodeIdFile)) fs.writeFileSync(nodeIdFile, NODE_ID, {mode:0o600});
const NODE_URL = String(process.env.NIFORT_NODE_URL || '').replace(/\/$/,'');
const FEDERATION_SECRET = process.env.NIFORT_FEDERATION_SECRET || '';
const PEER_URLS = [...new Set(String(process.env.NIFORT_PEERS || '').split(',').map(v=>v.trim().replace(/\/$/,'')).filter(v=>/^https?:\/\//i.test(v) && v!==NODE_URL))];
for (const url of PEER_URLS) db.prepare("INSERT INTO network_peers(url,status) VALUES(?,'configured') ON CONFLICT(url) DO NOTHING").run(url);
function federationSignature(pathname, timestamp, body='') {
 return crypto.createHmac('sha256',FEDERATION_SECRET).update(timestamp+'.'+pathname+'.'+body).digest('hex');
}
function requireFederation(req,res,next) {
 if(!FEDERATION_SECRET) return res.status(503).json({error:'Federation is not configured on this node'});
 const timestamp=String(req.header('x-nifort-time')||'');
 const signature=String(req.header('x-nifort-signature')||'');
 if(!/^\d+$/.test(timestamp)||Math.abs(Date.now()-Number(timestamp))>5*60_000) return res.status(401).json({error:'Expired federation request'});
 const expected=Buffer.from(federationSignature(req.originalUrl.split('?')[0],timestamp,req.method==='GET'?'':JSON.stringify(req.body||{})));
 const supplied=Buffer.from(signature);
 if(expected.length!==supplied.length||!crypto.timingSafeEqual(expected,supplied)) return res.status(401).json({error:'Invalid federation signature'});
 next();
}
async function peerGet(base,pathname) {
 const timestamp=String(Date.now());
 const signature=federationSignature(pathname.split('?')[0],timestamp);
 const response=await fetch(base+pathname,{headers:{'x-nifort-time':timestamp,'x-nifort-signature':signature},signal:AbortSignal.timeout(3500)});
 if(!response.ok) throw new Error('Peer returned '+response.status);
 return response.json();
}
async function peerPost(base,pathname,payload) {
 const timestamp=String(Date.now()), body=JSON.stringify(payload);
 const signature=federationSignature(pathname,timestamp,body);
 const response=await fetch(base+pathname,{method:'POST',headers:{'content-type':'application/json','x-nifort-time':timestamp,'x-nifort-signature':signature},body,signal:AbortSignal.timeout(5000)});
 if(!response.ok) throw new Error('Peer returned '+response.status);
 return response.json();
}
function shadowAccount(nodeUrl,remoteUser) {
 let row=db.prepare('SELECT u.id,u.username,u.display_name,u.avatar FROM remote_accounts r JOIN users u ON u.id=r.shadow_user_id WHERE r.node_url=? AND r.remote_id=?').get(nodeUrl,remoteUser.id);
 if(row) {
  db.prepare('UPDATE remote_accounts SET username=?,display_name=? WHERE node_url=? AND remote_id=?').run(remoteUser.username,remoteUser.displayName,nodeUrl,remoteUser.id);
  return row;
 }
 const id='remote-'+uid(), username='r_'+crypto.createHash('sha256').update(nodeUrl+'|'+remoteUser.id).digest('hex').slice(0,18);
 db.prepare('INSERT INTO users(id,username,display_name,password_hash,created_at) VALUES(?,?,?,?,?)').run(id,username,remoteUser.displayName||remoteUser.username,bcrypt.hashSync(crypto.randomBytes(32).toString('hex'),10),now());
 db.prepare('INSERT INTO remote_accounts(node_url,remote_id,username,display_name,shadow_user_id) VALUES(?,?,?,?,?)').run(nodeUrl,remoteUser.id,remoteUser.username,remoteUser.displayName||remoteUser.username,id);
 return {id,username,display_name:remoteUser.displayName||remoteUser.username,avatar:null};
}
async function deliverFederated(nodeUrl,payload) {
 const pathname='/federation/v1/messages';
 try { await peerPost(nodeUrl,pathname,payload); return true; }
 catch {
  db.prepare('INSERT INTO federation_outbox(id,node_url,pathname,payload,created_at) VALUES(?,?,?,?,?)').run(uid(),nodeUrl,pathname,JSON.stringify(payload),now());
  return false;
}
const tokenFor = user => jwt.sign({ sub: user.id }, SECRET, { expiresIn: '30d', issuer: 'nifort-messenger' });
function auth(req,res,next) {
  try {
    const raw = (req.headers.authorization || '').replace(/^Bearer\s+/i,'');
    const payload = jwt.verify(raw, SECRET, { issuer:'nifort-messenger' });
    req.user = db.prepare('SELECT id,username,display_name,avatar,created_at,phone FROM users WHERE id=?').get(payload.sub);
    if (!req.user) return res.status(401).json({error:'Аккаунт не найден'});
    next();
  } catch { return res.status(401).json({error:'Войдите в аккаунт'}); }
}
const safeUser = u => ({id:u.id,username:u.username,displayName:u.display_name,avatar:u.avatar,phone:u.phone||null});
app.post('/api/register', rateLimit({windowMs:15*60_000,limit:8}), (req,res)=>{
  const username = String(req.body.username||'').trim().toLowerCase();
  const displayName = String(req.body.displayName||'').trim();
  const password = String(req.body.password||'');
  if (!/^[a-z0-9_]{3,20}$/.test(username)) return res.status(400).json({error:'Логин: 3–20 символов, латиница, цифры и _'});
  if (displayName.length < 2 || displayName.length > 32) return res.status(400).json({error:'Имя должно содержать 2–32 символа'});
  if (password.length < 8 || password.length > 72) return res.status(400).json({error:'Пароль должен содержать минимум 8 символов'});
  if (db.prepare('SELECT id FROM users WHERE username=?').get(username)) return res.status(409).json({error:'Этот логин уже занят'});
  const user = {id:uid(),username,display_name:displayName,password_hash:bcrypt.hashSync(password,12),created_at:now()};
  db.prepare('INSERT INTO users(id,username,display_name,password_hash,created_at) VALUES(@id,@username,@display_name,@password_hash,@created_at)').run(user);
  res.status(201).json({token:tokenFor(user),user:safeUser(user)});
});
app.post('/api/login', rateLimit({windowMs:15*60_000,limit:15}), (req,res)=>{
  const username=String(req.body.username||'').trim().toLowerCase();
  const user=db.prepare('SELECT * FROM users WHERE username=?').get(username);
  if (!user || !bcrypt.compareSync(String(req.body.password||''),user.password_hash)) return res.status(401).json({error:'Неверный логин или пароль'});
  res.json({token:tokenFor(user),user:safeUser(user)});
});
app.get('/api/me',auth,(req,res)=>res.json({user:safeUser(req.user)}));
app.get('/api/users/search',auth,async (req,res)=>{
  const q=String(req.query.q||'').trim().replace(/^@/,'').slice(0,30);
  if(q.length<2) return res.json({users:[]});
  const local=db.prepare("SELECT id,username,display_name,avatar FROM users WHERE id<>? AND (username LIKE ? OR display_name LIKE ?) LIMIT 30").all(req.user.id,'%'+q+'%','%'+q+'%');
  const users=local.map(u=>({...safeUser(u),nodeId:NODE_ID,nodeUrl:NODE_URL||null,remote:false}));
  if(FEDERATION_SECRET && PEER_URLS.length) {
    const remote=await Promise.allSettled(PEER_URLS.map(async base=>{
      const result=await peerGet(base,'/federation/v1/users/search?q='+encodeURIComponent(q));
      db.prepare("UPDATE network_peers SET node_id=?,last_seen=?,status='online' WHERE url=?").run(result.nodeId||null,now(),base);
      return (result.users||[]).map(u=>({...u,remote:true,nodeUrl:u.nodeUrl||base}));
    }));
    for(const result of remote) if(result.status==='fulfilled') users.push(...result.value);
    for(let i=0;i<remote.length;i++) if(remote[i].status==='rejected') db.prepare("UPDATE network_peers SET status='offline' WHERE url=?").run(PEER_URLS[i]);
  }
  const unique=new Map();
  for(const user of users) { const key=(user.nodeUrl||'local')+'|'+user.username.toLowerCase(); if(!unique.has(key)) unique.set(key,user); }
  res.json({users:[...unique.values()].slice(0,50),scope:FEDERATION_SECRET?'federated':'this-node'});
});
function conversationBetween(a,b) {
  const found=db.prepare(`SELECT c.id FROM conversations c JOIN members m1 ON m1.conversation_id=c.id AND m1.user_id=? JOIN members m2 ON m2.conversation_id=c.id AND m2.user_id=? LIMIT 1`).get(a,b);
  if(found) return found.id;
  const id=uid(), ts=now();
  const tx=db.transaction(()=>{db.prepare('INSERT INTO conversations(id,created_at) VALUES(?,?)').run(id,ts);const add=db.prepare('INSERT INTO members(conversation_id,user_id) VALUES(?,?)');add.run(id,a);add.run(id,b);});
  tx(); return id;
}
app.post('/api/conversations',auth,(req,res)=>{
  const other=db.prepare('SELECT id FROM users WHERE id=?').get(String(req.body.userId||''));
  if(!other || other.id===req.user.id) return res.status(400).json({error:'Пользователь не найден'});
  const id=conversationBetween(req.user.id,other.id);
  res.json({conversationId:id});
});
app.post('/api/conversations/remote',auth,(req,res)=>{
 const nodeUrl=String(req.body.nodeUrl||'').replace(/\\/$/,'');
 const remoteUserId=String(req.body.remoteUserId||'');
 const username=String(req.body.username||'').trim();
 const displayName=String(req.body.displayName||username).trim();
 if(!PEER_URLS.includes(nodeUrl)||!remoteUserId||!username) return res.status(400).json({error:'Remote account is not on a configured peer'});
 const shadow=shadowAccount(nodeUrl,{id:remoteUserId,username,displayName});
 const id=conversationBetween(req.user.id,shadow.id);
 db.prepare('UPDATE conversations SET remote_node_url=?,remote_peer_id=? WHERE id=?').run(nodeUrl,remoteUserId,id);
 res.json({conversationId:id});
});
app.get('/api/conversations',auth,(req,res)=>{
 const rows=db.prepare(`SELECT c.id,c.created_at,c.kind,c.title,m.id AS message_id,m.type,m.body,m.file_url,m.created_at AS message_time,m.sender_id,
 CASE WHEN c.kind='group' THEN c.id ELSE u.id END AS other_id,
 CASE WHEN c.kind='group' THEN '' ELSE COALESCE(ra.username,u.username) END AS username,
 CASE WHEN c.kind='group' THEN c.title ELSE COALESCE(ra.display_name,u.display_name) END AS display_name,u.avatar
 FROM conversations c JOIN members mine ON mine.conversation_id=c.id AND mine.user_id=?
 LEFT JOIN members peer ON peer.conversation_id=c.id AND peer.user_id<>? AND c.kind='direct'
 LEFT JOIN users u ON u.id=peer.user_id
 LEFT JOIN remote_accounts ra ON ra.shadow_user_id=u.id
 LEFT JOIN messages m ON m.id=(SELECT id FROM messages WHERE conversation_id=c.id ORDER BY created_at DESC LIMIT 1)
 WHERE c.kind IN ('direct','group') ORDER BY COALESCE(m.created_at,c.created_at) DESC`).all(req.user.id,req.user.id);
 res.json({conversations:rows.map(r=>({id:r.id,kind:r.kind,title:r.title,createdAt:r.created_at,peer:{id:r.other_id,username:r.username||'',displayName:r.display_name||r.title||'Диалог',avatar:r.avatar},lastMessage:r.message_id?{type:r.type,body:r.body,fileUrl:r.file_url,createdAt:r.message_time,senderId:r.sender_id}:null}))});
});

// Groups: each group is a conversation with explicit member roles.
app.post('/api/groups',auth,(req,res)=>{
 const title=String(req.body.title||'').trim().slice(0,64);
 const description=String(req.body.description||'').trim().slice(0,280);
 if(title.length<2) return res.status(400).json({error:'Название группы должно содержать минимум 2 символа'});
 const id=uid(),ts=now();
 const tx=db.transaction(()=>{
  db.prepare("INSERT INTO conversations(id,created_at,kind,title,owner_id) VALUES(?,?,'group',?,?)").run(id,ts,title,req.user.id);
  db.prepare('INSERT INTO members(conversation_id,user_id) VALUES(?,?)').run(id,req.user.id);
  db.prepare("INSERT INTO group_profiles(conversation_id,description,created_at) VALUES(?,?,?)").run(id,description,ts);
 });
 tx(); res.status(201).json({id,title,description,createdAt:ts});
});
app.get('/api/groups',auth,(req,res)=>{
 const groups=db.prepare("SELECT c.id,c.title,g.description,c.created_at,(SELECT COUNT(*) FROM members m WHERE m.conversation_id=c.id) AS memberCount FROM conversations c JOIN members mine ON mine.conversation_id=c.id AND mine.user_id=? LEFT JOIN group_profiles g ON g.conversation_id=c.id WHERE c.kind='group' ORDER BY c.created_at DESC").all(req.user.id);
 res.json({groups});
});
app.post('/api/groups/:id/members',auth,(req,res)=>{
 const id=req.params.id, target=String(req.body.userId||'');
 if(!isMember(id,req.user.id)||!db.prepare("SELECT 1 FROM conversations WHERE id=? AND kind='group'").get(id)) return res.status(403).json({error:'Нет доступа к группе'});
 const role=db.prepare('SELECT owner_id FROM conversations WHERE id=?').get(id);
 if(role.owner_id!==req.user.id) return res.status(403).json({error:'Добавлять участников может создатель группы'});
 if(!db.prepare('SELECT id FROM users WHERE id=?').get(target)) return res.status(404).json({error:'Пользователь не найден'});
 db.prepare('INSERT OR IGNORE INTO members(conversation_id,user_id) VALUES(?,?)').run(id,target);
 res.json({ok:true});
});
app.post('/api/channels',auth,(req,res)=>{
 const title=String(req.body.title||'').trim().slice(0,64), username=String(req.body.username||'').trim().toLowerCase().replace(/^@/,'');
 const description=String(req.body.description||'').trim().slice(0,280), isPublic=req.body.isPublic!==false;
 if(title.length<2) return res.status(400).json({error:'Название канала должно содержать минимум 2 символа'});
 if(username&&!/^[a-z0-9_]{3,24}$/.test(username)) return res.status(400).json({error:'Ссылка канала: 3–24 символа, латиница, цифры и _'});
 const id=uid(),ts=now();
 try {
  db.prepare('INSERT INTO channels(id,username,title,description,owner_id,is_public,created_at) VALUES(?,?,?,?,?,?,?)').run(id,username||null,title,description,req.user.id,isPublic?1:0,ts);
  db.prepare("INSERT INTO channel_members(channel_id,user_id,role,joined_at) VALUES(?,?,'owner',?)").run(id,req.user.id,ts);
 } catch(e) { if(String(e.message).includes('UNIQUE')) return res.status(409).json({error:'Ссылка канала уже занята'}); throw e; }
 res.status(201).json({id,username,title,description,isPublic,subscribers:1,createdAt:ts});
});
app.get('/api/channels',auth,(req,res)=>{
 const q=String(req.query.q||'').trim().replace(/^@/,'').slice(0,40);
 const rows=q.length>=2
  ? db.prepare("SELECT c.id,c.username,c.title,c.description,c.is_public AS isPublic,(SELECT COUNT(*) FROM channel_members m WHERE m.channel_id=c.id) AS subscribers FROM channels c WHERE c.is_public=1 AND (c.username LIKE ? OR c.title LIKE ?) ORDER BY c.title LIMIT 40").all('%'+q+'%','%'+q+'%')
  : db.prepare("SELECT c.id,c.username,c.title,c.description,c.is_public,(SELECT COUNT(*) FROM channel_members m WHERE m.channel_id=c.id) AS subscribers FROM channels c JOIN channel_members m ON m.channel_id=c.id AND m.user_id=? ORDER BY c.created_at DESC").all(req.user.id);
 res.json({channels:rows});
});
app.post('/api/channels/:id/join',auth,(req,res)=>{
 const channel=db.prepare('SELECT id,is_public FROM channels WHERE id=?').get(req.params.id);
 if(!channel||!channel.is_public) return res.status(404).json({error:'Публичный канал не найден'});
 db.prepare("INSERT OR IGNORE INTO channel_members(channel_id,user_id,role,joined_at) VALUES(?,?,'subscriber',?)").run(channel.id,req.user.id,now());
 res.json({ok:true});
});
app.get('/api/channels/:id/messages',auth,(req,res)=>{
 if(!db.prepare('SELECT 1 FROM channel_members WHERE channel_id=? AND user_id=?').get(req.params.id,req.user.id)) return res.status(403).json({error:'Сначала подпишитесь на канал'});
 const rows=db.prepare('SELECT m.id,m.body,m.created_at,u.id AS sender_id,u.username,u.display_name FROM channel_messages m JOIN users u ON u.id=m.sender_id WHERE m.channel_id=? ORDER BY m.created_at DESC LIMIT 100').all(req.params.id).reverse();
 res.json({messages:rows.map(m=>({id:m.id,body:m.body,createdAt:m.created_at,sender:{id:m.sender_id,username:m.username,displayName:m.display_name}}))});
});
app.post('/api/channels/:id/messages',auth,(req,res)=>{
 const c=db.prepare('SELECT owner_id FROM channels WHERE id=?').get(req.params.id);
 if(!c||c.owner_id!==req.user.id) return res.status(403).json({error:'Публиковать может владелец канала'});
 const body=String(req.body.body||'').trim().slice(0,4000);
 if(!body) return res.status(400).json({error:'Пустая публикация'});
 const m={id:uid(),channel_id:req.params.id,sender_id:req.user.id,body,created_at:now()};
 db.prepare('INSERT INTO channel_messages(id,channel_id,sender_id,body,created_at) VALUES(@id,@channel_id,@sender_id,@body,@created_at)').run(m);
 res.status(201).json({message:{id:m.id,body,createdAt:m.created_at,sender:safeUser(req.user)}});
});
\nfunction isMember(conversationId,userId){return !!db.prepare('SELECT 1 FROM members WHERE conversation_id=? AND user_id=?').get(conversationId,userId);}
app.post('/api/messages',auth,async (req,res)=>{
 const conversationId=String(req.body.conversationId||'');
 if(!isMember(conversationId,req.user.id)) return res.status(403).json({error:'Нет доступа к диалогу'});
 const type=req.body.type==='voice'?'voice':'text';
 const remote=db.prepare('SELECT remote_node_url,remote_peer_id,remote_conversation_id FROM conversations WHERE id=?').get(conversationId);
 if(remote?.remote_node_url&&type!=='text') return res.status(400).json({error:'Голосовые и файлы между узлами появятся в следующем обновлении'});
 const body=type==='text'?String(req.body.body||'').trim().slice(0,4000):null;
 const fileUrl=type==='voice'&&typeof req.body.fileUrl==='string'&&req.body.fileUrl.startsWith('/media/')?req.body.fileUrl:null;
 if((type==='text'&&!body)||(type==='voice'&&!fileUrl)) return res.status(400).json({error:'Пустое сообщение'});
 const m={id:uid(),conversation_id:conversationId,sender_id:req.user.id,type,body,file_url:fileUrl,duration:Math.min(600,Math.max(0,Number(req.body.duration)||0)),created_at:now()};
 db.prepare('INSERT INTO messages(id,conversation_id,sender_id,type,body,file_url,duration,created_at) VALUES(@id,@conversation_id,@sender_id,@type,@body,@file_url,@duration,@created_at)').run(m);
 const out=formatMessage({...m,username:req.user.username,display_name:req.user.display_name});
 let delivery='local';
 if(remote?.remote_node_url) {
  const payload={fromNodeUrl:NODE_URL,fromUser:safeUser(req.user),toUserId:remote.remote_peer_id,conversationId:remote.remote_conversation_id||conversationId,message:out};
  delivery=await deliverFederated(remote.remote_node_url,payload)?'delivered':'pending';
 }
 io.to('conversation:'+conversationId).emit('message:new',out);
 db.prepare('SELECT user_id FROM members WHERE conversation_id=? AND user_id<>?').all(conversationId,req.user.id).forEach(p=>io.to('user:'+p.user_id).emit('conversation:update',{conversationId,message:out}));
 res.status(201).json({message:out,delivery});
});



app.get('/api/conversations/:id/messages',auth,(req,res)=>{
 if(!isMember(req.params.id,req.user.id)) return res.status(403).json({error:'Нет доступа'});
 const before=String(req.query.before||'9999-12-31T23:59:59.999Z');
 const rows=db.prepare('SELECT m.id,m.conversation_id,m.sender_id,m.type,m.body,m.file_url,m.duration,m.created_at,u.username,u.display_name FROM messages m JOIN users u ON u.id=m.sender_id WHERE m.conversation_id=? AND m.created_at<? ORDER BY m.created_at DESC LIMIT 60').all(req.params.id,before).reverse();
 res.json({messages:rows.map(formatMessage)});
});
function formatMessage(m){return {id:m.id,conversationId:m.conversation_id,senderId:m.sender_id,type:m.type,body:m.body,fileUrl:m.file_url,duration:m.duration,createdAt:m.created_at,sender:{username:m.username,displayName:m.display_name}};}
const uploadDir=path.join(DATA,'uploads');fs.mkdirSync(uploadDir,{recursive:true});
const storage=multer.diskStorage({destination:uploadDir,filename:(req,file,cb)=>cb(null,uid()+path.extname(file.originalname).toLowerCase())});
const upload=multer({storage,limits:{fileSize:12*1024*1024},fileFilter:(req,file,cb)=>cb(null,/^(audio\\/(webm|ogg|mp4|mpeg|wav|aac)|image\\/(jpeg|png|webp|gif))$/.test(file.mimetype))});
app.post('/api/upload',auth,upload.single('file'),(req,res)=>{
 if(!req.file)return res.status(400).json({error:'Поддерживаются аудио и изображения до 12 МБ'});
 res.json({url:'/media/'+req.file.filename,mime:req.file.mimetype,size:req.file.size});
});
app.use('/media',express.static(uploadDir,{maxAge:'7d',immutable:true}));
io.use((socket,next)=>{
 try {
  const p=jwt.verify(socket.handshake.auth?.token,SECRET,{issuer:'nifort-messenger'});
  const u=db.prepare('SELECT id,username,display_name,avatar FROM users WHERE id=?').get(p.sub);
  if(!u)return next(new Error('unauthorized'));
  socket.user=u;next();
 } catch { next(new Error('unauthorized')); }
});
io.on('connection',socket=>{
 socket.join('user:'+socket.user.id);
 socket.on('conversation:join',id=>{if(typeof id==='string'&&isMember(id,socket.user.id))socket.join('conversation:'+id);});
 socket.on('message:send',data=>{
  if(!data||typeof data.conversationId!=='string'||!isMember(data.conversationId,socket.user.id))return;
  const type=data.type==='voice'?'voice':'text';
  const body=type==='text'?String(data.body||'').trim().slice(0,4000):null;
  const fileUrl=type==='voice'&&typeof data.fileUrl==='string'&&data.fileUrl.startsWith('/media/')?data.fileUrl:null;
  if(type==='text'&&!body||type==='voice'&&!fileUrl)return;
  const m={id:uid(),conversation_id:data.conversationId,sender_id:socket.user.id,type,body,file_url:fileUrl,duration:Math.min(600,Math.max(0,Number(data.duration)||0)),created_at:now()};
  db.prepare('INSERT INTO messages(id,conversation_id,sender_id,type,body,file_url,duration,created_at) VALUES(@id,@conversation_id,@sender_id,@type,@body,@file_url,@duration,@created_at)').run(m);
  const out=formatMessage({...m,username:socket.user.username,display_name:socket.user.display_name});
  io.to('conversation:'+data.conversationId).emit('message:new',out);
  const peers=db.prepare('SELECT user_id FROM members WHERE conversation_id=? AND user_id<>?').all(data.conversationId,socket.user.id);
  peers.forEach(p=>io.to('user:'+p.user_id).emit('conversation:update',{conversationId:data.conversationId,message:out}));
 });
 socket.on('typing',data=>{if(data&&isMember(data.conversationId,socket.user.id))socket.to('conversation:'+data.conversationId).emit('typing',{conversationId:data.conversationId,userId:socket.user.id});});
});
app.get('/',(req,res)=>res.status(200).type('text').send('nifort Messenger API'));
const outboxTimer=setInterval(async()=>{
 const pending=db.prepare('SELECT * FROM federation_outbox ORDER BY created_at LIMIT 20').all();
 for(const item of pending) {
  try {
   await peerPost(item.node_url,item.pathname,JSON.parse(item.payload));
   db.prepare('DELETE FROM federation_outbox WHERE id=?').run(item.id);
  } catch {
   db.prepare('UPDATE federation_outbox SET attempts=attempts+1 WHERE id=?').run(item.id);
  }
 }
},10000);
outboxTimer.unref();
server.listen(PORT,HOST,()=>console.log('Nifort Messenger listening on http://'+HOST+':'+PORT));
process.on('SIGINT',()=>{clearInterval(outboxTimer);db.close();server.close(()=>process.exit(0));});
