using System.Collections.ObjectModel;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using System.Windows.Media;
using System.Diagnostics;
using NAudio.Wave;
using System.Security.Cryptography;
using System.Text;

namespace Nifort;
public partial class MainWindow : Window {
    private static readonly HttpClient Http = new();
    private static string Api => (Environment.GetEnvironmentVariable("NIFORT_NODE_URL") ?? "http://127.0.0.1:3000").TrimEnd('/');
    private string? token;
    private Conversation? active;
    private readonly ObservableCollection<Conversation> chats = new();
    private readonly ObservableCollection<Message> messages = new();
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(3) };
    private WaveInEvent? recorder;
    private WaveFileWriter? writer;
    private Stopwatch? recordingClock;
    private string? recordingPath;
    private readonly MediaPlayer mediaPlayer = new();
    private static readonly JsonSerializerOptions Json = new() { PropertyNameCaseInsensitive = true };
    public MainWindow() { InitializeComponent(); ChatList.ItemsSource=chats; MessageList.ItemsSource=messages; timer.Tick += async (_,_) => await RefreshAsync(); token=LoadSession(); if(token!=null){AuthOverlay.Visibility=Visibility.Collapsed; _=RefreshAsync(); timer.Start();} }
    private async Task<T> Get<T>(string path) { using var req=new HttpRequestMessage(HttpMethod.Get,Api+path); if(token!=null) req.Headers.Authorization=new AuthenticationHeaderValue("Bearer",token); using var res=await Http.SendAsync(req); var body=await res.Content.ReadAsStringAsync(); if(!res.IsSuccessStatusCode) throw new Exception(body); return JsonSerializer.Deserialize<T>(body,Json)!; }
    private async Task<T> Post<T>(string path,object data) { using var req=new HttpRequestMessage(HttpMethod.Post,Api+path){Content=new StringContent(JsonSerializer.Serialize(data),System.Text.Encoding.UTF8,"application/json")}; if(token!=null) req.Headers.Authorization=new AuthenticationHeaderValue("Bearer",token); using var res=await Http.SendAsync(req); var body=await res.Content.ReadAsStringAsync(); if(!res.IsSuccessStatusCode) throw new Exception(body); return JsonSerializer.Deserialize<T>(body,Json)!; }
    private async void Register_Click(object sender,RoutedEventArgs e) { await Authenticate(true); }
    private async void Login_Click(object sender,RoutedEventArgs e) { await Authenticate(false); }
    private async Task Authenticate(bool register) {
        try {
            var username=UsernameInput.Text.Trim().ToLowerInvariant();
            var password=PasswordInput.Password;
            var payload=new Dictionary<string,string> { ["username"]=username, ["password"]=password };
            if(register) payload["displayName"]=NameInput.Text.Trim();
            var route=register?"/api/register":"/api/login";
            var r=await Post<AuthResult>(route,payload);
            token=r.Token; SaveSession(token); AuthOverlay.Visibility=Visibility.Collapsed;
            AuthStatus.Text=""; await RefreshAsync(); timer.Start();
        } catch(Exception ex) { AuthStatus.Text=ex.Message; }
    }
    private async Task RefreshAsync() { if(token==null)return; try { var r=await Get<ConversationsResult>("/api/conversations"); chats.Clear(); foreach(var c in r.Conversations) chats.Add(c); if(active!=null) await LoadMessages(active); } catch { } }
    private async Task LoadMessages(Conversation c) { var r=await Get<MessagesResult>("/api/conversations/"+c.Id+"/messages"); messages.Clear(); foreach(var m in r.Messages) messages.Add(m); }
    private async void ChatList_SelectionChanged(object sender,SelectionChangedEventArgs e) { if(ChatList.SelectedItem is Conversation c){active=c; HeaderTitle.Text=c.Peer.DisplayName; await LoadMessages(c);} }
    private async void Send_Click(object sender,RoutedEventArgs e) { await SendMessage(); }
    private async void MessageInput_KeyDown(object sender,KeyEventArgs e) { if(e.Key==Key.Enter){e.Handled=true;await SendMessage();} }
    private async Task SendMessage() { if(active==null||string.IsNullOrWhiteSpace(MessageInput.Text))return; var text=MessageInput.Text; MessageInput.Clear(); try { await Post<JsonElement>("/api/messages",new {conversationId=active.Id,type="text",body=text}); await RefreshAsync(); } catch(Exception ex){MessageBox.Show(ex.Message,"nifort");} }
    private async void NewChat_Click(object sender,RoutedEventArgs e) {
        var name=Microsoft.VisualBasic.Interaction.InputBox("Поиск по @username","Новый диалог");
        if(string.IsNullOrWhiteSpace(name))return;
        try {
            var users=await Get<UsersResult>("/api/users/search?q="+Uri.EscapeDataString(name));
            var u=users.Users.FirstOrDefault();
            if(u==null)throw new Exception("Пользователь не найден");
            if(u.Remote==true) {
                if(string.IsNullOrWhiteSpace(u.NodeUrl))throw new Exception("Узел пользователя не передал адрес");
                await Post<JsonElement>("/api/conversations/remote",new {nodeUrl=u.NodeUrl,remoteUserId=u.Id,username=u.Username,displayName=u.DisplayName});
            } else {
                await Post<JsonElement>("/api/conversations",new {userId=u.Id});
            }
            await RefreshAsync();
        } catch(Exception ex){MessageBox.Show(ex.Message,"nifort");}
    }
    private async void NewGroup_Click(object sender,RoutedEventArgs e) { var title=Microsoft.VisualBasic.Interaction.InputBox("Название группы","Новая группа"); if(string.IsNullOrWhiteSpace(title))return; try { await Post<JsonElement>("/api/groups",new {title,description=""}); await RefreshAsync(); } catch(Exception ex){MessageBox.Show(ex.Message,"nifort");} }
    private async void NewChannel_Click(object sender,RoutedEventArgs e) { var title=Microsoft.VisualBasic.Interaction.InputBox("Название канала","Новый канал"); if(string.IsNullOrWhiteSpace(title))return; var username=Microsoft.VisualBasic.Interaction.InputBox("Уникальный адрес канала (латиница)","Новый канал"); try { await Post<JsonElement>("/api/channels",new {title,username,description="",isPublic=true}); MessageBox.Show("Канал создан","nifort"); } catch(Exception ex){MessageBox.Show(ex.Message,"nifort");} }
    private static string SessionFile => System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),"Nifort","session.bin");
    private static void SaveSession(string value) {
        System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(SessionFile)!);
        var encrypted=ProtectedData.Protect(Encoding.UTF8.GetBytes(value),null,DataProtectionScope.CurrentUser);
        System.IO.File.WriteAllBytes(SessionFile,encrypted);
    }
    private static string? LoadSession() {
        try { return System.IO.File.Exists(SessionFile)?Encoding.UTF8.GetString(ProtectedData.Unprotect(System.IO.File.ReadAllBytes(SessionFile),null,DataProtectionScope.CurrentUser)):null; }
        catch { return null; }
    }
    private static void ClearSession() { try { if(System.IO.File.Exists(SessionFile))System.IO.File.Delete(SessionFile); } catch { } }
    private async void Record_Click(object sender,RoutedEventArgs e) {
        if (recorder == null) {
            if (active == null) { MessageBox.Show("Сначала откройте диалог.","nifort"); return; }
            try {
                recordingPath=System.IO.Path.Combine(System.IO.Path.GetTempPath(),"nifort-"+Guid.NewGuid()+".wav");
                var format=new WaveFormat(44100,1);
                writer=new WaveFileWriter(recordingPath,format);
                recorder=new WaveInEvent { WaveFormat=format };
                recorder.DataAvailable += (_,a) => writer?.Write(a.Buffer,0,a.BytesRecorded);
                recorder.StartRecording();
                recordingClock=Stopwatch.StartNew();
                RecordButton.Content="■";
                RecordButton.Background=new SolidColorBrush(Color.FromRgb(110,35,35));
            } catch(Exception ex) { recorder?.Dispose(); recorder=null; writer?.Dispose(); writer=null; MessageBox.Show(ex.Message,"Микрофон"); }
            return;
        }
        try {
            var current=recorder;
            var stopped=new TaskCompletionSource<bool>();
            current.RecordingStopped += (_,_) => stopped.TrySetResult(true);
            current.StopRecording();
            await stopped.Task;
            current.Dispose(); recorder=null;
            writer?.Dispose(); writer=null;
            var duration=recordingClock?.Elapsed.TotalSeconds ?? 0;
            recordingClock?.Stop();
            RecordButton.Content="◉";
            RecordButton.Background=new SolidColorBrush(Color.FromRgb(37,45,36));
            if(recordingPath!=null) await UploadAndSendVoice(recordingPath,duration);
        } catch(Exception ex) { MessageBox.Show(ex.Message,"Голосовое сообщение"); }
    }
    private async Task UploadAndSendVoice(string path,double duration) {
        var bytes=await System.IO.File.ReadAllBytesAsync(path);
        using var form=new MultipartFormDataContent();
        var audio=new ByteArrayContent(bytes); audio.Headers.ContentType=new System.Net.Http.Headers.MediaTypeHeaderValue("audio/wav");
        form.Add(audio,"file","voice.wav");
        using var request=new HttpRequestMessage(HttpMethod.Post,Api+"/api/upload"){Content=form};
        request.Headers.Authorization=new AuthenticationHeaderValue("Bearer",token);
        using var response=await Http.SendAsync(request);
        var json=await response.Content.ReadAsStringAsync();
        if(!response.IsSuccessStatusCode) throw new Exception(json);
        var uploaded=JsonSerializer.Deserialize<UploadResult>(json,Json)!;
        await Post<JsonElement>("/api/messages",new {conversationId=active!.Id,type="voice",fileUrl=uploaded.Url,duration=duration.ToString(System.Globalization.CultureInfo.InvariantCulture)});
        try { System.IO.File.Delete(path); } catch { }
        await RefreshAsync();
    }
    private void PlayVoice_Click(object sender,RoutedEventArgs e) {
        if(sender is Button { Tag: string path } && !string.IsNullOrWhiteSpace(path)) { mediaPlayer.Open(new Uri(Api+path)); mediaPlayer.Play(); }
    }
    private void Logout_Click(object sender,RoutedEventArgs e){timer.Stop();token=null;ClearSession();chats.Clear();messages.Clear();active=null;AuthOverlay.Visibility=Visibility.Visible;}
}
public record CodeResult(bool Ok,string? DebugCode);
public record AuthResult(string Token,User User);
public record User(string Id,string Username,string DisplayName,string? NodeUrl=null,string? NodeId=null,bool? Remote=null);
public record Peer(string Id,string Username,string DisplayName);
public record LastMessage(string Type,string? Body,string CreatedAt);
public record Conversation(string Id,Peer Peer,LastMessage? LastMessage){public string Preview=>LastMessage?.Type=="voice"?"Голосовое сообщение":LastMessage?.Body??"Начните общение";}
public record Message(string Id,string SenderId,string Type,string? Body,string? FileUrl,double? Duration){public string DisplayBody=>Type=="voice"?$"Голосовое сообщение · {Math.Round(Duration??0)} сек":Body??"";public bool HasVoice=>Type=="voice"&&!string.IsNullOrEmpty(FileUrl);}
public record UploadResult(string Url,string Mime,int Size);
public record ConversationsResult(List<Conversation> Conversations);
public record MessagesResult(List<Message> Messages);
public record UsersResult(List<User> Users);
