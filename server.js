const express = require('express');
const http = require('http');
const socketIo = require('socket.io');
const path = require('path');

const app = express();
const server = http.createServer(app);
const io = socketIo(server, {
    cors: {
        origin: "*",
        methods: ["GET", "POST"],
        credentials: true
    },
    transports: ['websocket', 'polling']
});

// Раздаем статику
app.use(express.static(path.join(__dirname)));

// Хранилище сообщений и пользователей
let messages = [];
let users = {};

// Очистка старых сообщений (оставляем последние 100)
const MAX_MESSAGES = 100;

io.on('connection', (socket) => {
    console.log(`🔵 Пользователь подключился: ${socket.id}`);
    
    // Отправляем историю новому пользователю
    socket.emit('history', messages);
    
    // Отправляем список онлайн пользователей
    io.emit('users_update', Object.values(users));

    // Регистрация пользователя
    socket.on('register', (username) => {
        const oldUser = Object.keys(users).find(key => users[key] === username);
        if (oldUser) {
            delete users[oldUser];
        }
        
        users[socket.id] = username;
        socket.username = username;
        
        // Уведомляем всех о новом пользователе
        io.emit('user_joined', {
            id: socket.id,
            name: username,
            users: Object.values(users)
        });
        
        io.emit('users_update', Object.values(users));
        console.log(`👤 ${username} присоединился к чату`);
    });

    // Получение нового сообщения
    socket.on('newMessage', (data) => {
        const msg = {
            id: Date.now(),
            text: data.text,
            sender: data.sender,
            senderId: socket.id,
            time: new Date().toLocaleTimeString(),
            timestamp: Date.now()
        };
        
        messages.push(msg);
        
        // Ограничиваем историю
        if (messages.length > MAX_MESSAGES) {
            messages = messages.slice(-MAX_MESSAGES);
        }
        
        // Отправляем ВСЕМ (включая отправителя)
        io.emit('newMessage', msg);
        console.log(`💬 ${msg.sender}: ${msg.text}`);
    });

    // Набор текста (печатает...)
    socket.on('typing', (isTyping) => {
        socket.broadcast.emit('user_typing', {
            id: socket.id,
            name: socket.username || 'Аноним',
            isTyping: isTyping
        });
    });

    // Отключение пользователя
    socket.on('disconnect', () => {
        const username = users[socket.id] || 'Неизвестный';
        delete users[socket.id];
        
        io.emit('user_left', {
            id: socket.id,
            name: username,
            users: Object.values(users)
        });
        
        io.emit('users_update', Object.values(users));
        console.log(`🔴 ${username} покинул чат`);
    });
});

const PORT = 3000;
server.listen(PORT, '0.0.0.0', () => {
    console.log(`
╔═══════════════════════════════════════╗
║   ✅ ЧАТ-СЕРВЕР ЗАПУЩЕН!             ║
╠═══════════════════════════════════════╣
║   📡 Порт: ${PORT}                      ║
║   🌐 Локальный: http://localhost:${PORT} ║
║   📱 iPhone: http://ВАШ_IP:${PORT}    ║
╚═══════════════════════════════════════╝
    `);
});