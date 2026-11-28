using System.Collections.ObjectModel;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using System.Diagnostics;
using NAudio.Wave;

namespace Nifort;
public partial class MainWindow : Window {
    private static readonly HttpClient Http = new();
    private const string Api = "https://YOUR-MESSENGER-SERVER.example";
    private string? token, phone;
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
    public MainWindow() { InitializeComponent(); ChatList.ItemsSource=chats; MessageList.ItemsSource=messages; timer.Tick += async (_,_) => await RefreshAsync(); }
    private async Task<T> Get<T>(string path) { using var req=new HttpRequestMessage(HttpMethod.Get,Api+path); if(token!=null) req.Headers.Authorization=new AuthenticationHeaderValue("Bearer",token); using var res=await Http.SendAsync(req); var body=await res.Content.ReadAsStringAsync(); if(!res.IsSuccessStatusCode) throw new Exception(body); return JsonSerializer.Deserialize<T>(body,Json)!; }
    private async Task<T> Post<T>(string path,object data) { using var req=new HttpRequestMessage(HttpMethod.Post,Api+path){Content=new StringContent(JsonSerializer.Serialize(data),System.Text.Encoding.UTF8,"application/json")}; if(token!=null) req.Headers.Authorization=new AuthenticationHeaderValue("Bearer",token); using var res=await Http.SendAsync(req); var body=await res.Content.ReadAsStringAsync(); if(!res.IsSuccessStatusCode) throw new Exception(body); return JsonSerializer.Deserialize<T>(body,Json)!; }
    private async void RequestCode_Click(object sender,RoutedEventArgs e) { try { phone=PhoneInput.Text.Trim(); var r=await Post<CodeResult>("/api/auth/request-code",new {phone}); CodeInput.Visibility=Visibility.Visible; VerifyButton.Visibility=Visibility.Visible; AuthStatus.Text=r.DebugCode is null?"Код отправлен. Проверьте SMS.":"Тестовый код: "+r.DebugCode; } catch(Exception ex){AuthStatus.Text=ex.Message;} }
    private async void Verify_Click(object sender,RoutedEventArgs e) { try { var r=await Post<AuthResult>("/api/auth/verify-code",new {phone,code=CodeInput.Text,displayName=NameInput.Text}); token=r.Token; AuthOverlay.Visibility=Visibility.Collapsed; await RefreshAsync(); timer.Start(); } catch(Exception ex){AuthStatus.Text=ex.Message;} }
    private async Task RefreshAsync() { if(token==null)return; try { var r=await Get<ConversationsResult>("/api/conversations"); chats.Clear(); foreach(var c in r.Conversations) chats.Add(c); if(active!=null) await LoadMessages(active); } catch { } }
    private async Task LoadMessages(Conversation c) { var r=await Get<MessagesResult>("/api/conversations/"+c.Id+"/messages"); messages.Clear(); foreach(var m in r.Messages) messages.Add(m); }
    private async void ChatList_SelectionChanged(object sender,SelectionChangedEventArgs e) { if(ChatList.SelectedItem is Conversation c){active=c; HeaderTitle.Text=c.Peer.DisplayName; await LoadMessages(c);} }
    private async void Send_Click(object sender,RoutedEventArgs e) { await SendMessage(); }
    private async void MessageInput_KeyDown(object sender,KeyEventArgs e) { if(e.Key==Key.Enter){e.Handled=true;await SendMessage();} }
    private async Task SendMessage() { if(active==null||string.IsNullOrWhiteSpace(MessageInput.Text))return; var text=MessageInput.Text; MessageInput.Clear(); try { await Post<JsonElement>("/api/messages",new {conversationId=active.Id,type="text",body=text}); await RefreshAsync(); } catch(Exception ex){MessageBox.Show(ex.Message,"nifort");} }
    private async void NewChat_Click(object sender,RoutedEventArgs e) { var name=Microsoft.VisualBasic.Interaction.InputBox("Логин пользователя","Новый диалог"); if(string.IsNullOrWhiteSpace(name))return; try { var users=await Get<UsersResult>("/api/users/search?q="+Uri.EscapeDataString(name)); var u=users.Users.FirstOrDefault(); if(u==null)throw new Exception("Пользователь не найден"); await Post<JsonElement>("/api/conversations",new {userId=u.Id}); await RefreshAsync(); } catch(Exception ex){MessageBox.Show(ex.Message,"nifort");} }
    private void Logout_Click(object sender,RoutedEventArgs e){timer.Stop();token=null;chats.Clear();messages.Clear();active=null;AuthOverlay.Visibility=Visibility.Visible;}
}
public record CodeResult(bool Ok,string? DebugCode);
public record AuthResult(string Token,User User);
public record User(string Id,string Username,string DisplayName);
public record Peer(string Id,string Username,string DisplayName);
public record LastMessage(string Type,string? Body,string CreatedAt);
public record Conversation(string Id,Peer Peer,LastMessage? LastMessage){public string Preview=>LastMessage?.Body??"Начните общение";}
public record Message(string Id,string SenderId,string Type,string? Body,string? FileUrl,double? Duration){public string DisplayBody=>Type=="voice"?$"Голосовое сообщение · {Math.Round(Duration??0)} сек":Body??"";public bool HasVoice=>Type=="voice"&&!string.IsNullOrEmpty(FileUrl);}
public record UploadResult(string Url,string Mime,int Size);
public record ConversationsResult(List<Conversation> Conversations);
public record MessagesResult(List<Message> Messages);
public record UsersResult(List<User> Users);
