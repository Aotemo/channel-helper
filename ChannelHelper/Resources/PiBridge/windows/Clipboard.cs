// Windows .NET Framework 4.8, C# 5 (inbox compiler).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

internal static class PiClipboard
{
    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    private sealed class SharedImage
    {
        internal byte[] Digest, Png;
    }

    private static readonly List<SharedImage> Recent = new List<SharedImage>();
    private static readonly Stopwatch Grant = new Stopwatch();
    private static readonly Stopwatch PreviewDelay = new Stopwatch();
    private static readonly TcpListener Listener = new TcpListener(IPAddress.Loopback, 18944);
    private static string host;
    private static byte[] key;
    private static Form preview;
    private static PictureBox picture;

    // Only the network thread accesses the grant and image cache.
    private static bool Authorized()
    {
        if (Grant.IsRunning && Grant.Elapsed < TimeSpan.FromHours(1)) return true;
        Recent.Clear();
        Grant.Reset();
        return false;
    }

    private static bool Approve()
    {
        using (var dialog = new Form { Text = "Pi Clipboard", TopMost = true,
            StartPosition = FormStartPosition.CenterScreen, FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false, MinimizeBox = false, ClientSize = new Size(450, 160) })
        using (var timeout = new System.Windows.Forms.Timer { Interval = 30000 })
        {
            var deny = new Button { Text = "拒绝", DialogResult = DialogResult.Cancel, Bounds = new Rectangle(215, 116, 90, 32) };
            var allow = new Button { Text = "允许 60 分钟", DialogResult = DialogResult.OK, Bounds = new Rectangle(315, 116, 120, 32) };
            dialog.Controls.Add(new Label { Bounds = new Rectangle(15, 12, 420, 100),
                Text = "允许 " + host + " 在接下来的 60 分钟内读取剪贴板图片并预览已发送的图片吗？\n\n即使不按粘贴键，服务器也能主动请求图片。仅允许可信服务器。" });
            dialog.Controls.Add(deny);
            dialog.Controls.Add(allow);
            dialog.AcceptButton = dialog.CancelButton = deny;
            timeout.Tick += delegate { dialog.Close(); };
            timeout.Start();
            return dialog.ShowDialog() == DialogResult.OK;
        }
    }

    private static byte[] Capture(bool approved, out char status)
    {
        status = 'N';
        uint version = GetClipboardSequenceNumber();
        if (!Clipboard.ContainsImage()) return null;
        status = 'D';
        if ((!approved && !Approve()) || version == 0 || version != GetClipboardSequenceNumber()) return null;
        using (var image = Clipboard.GetImage())
        using (var output = new MemoryStream())
        {
            if (version != GetClipboardSequenceNumber()) return null;
            status = 'E';
            if (image == null) return null;
            image.Save(output, ImageFormat.Png);
            if (output.Length > 32 * 1024 * 1024) return null;
            status = 'P';
            return output.ToArray();
        }
    }

    private static void ShowImage(byte[] png)
    {
        if (preview == null || preview.IsDisposed)
        {
            preview = new Form { Text = "Pi Preview", ClientSize = new Size(900, 600) };
            picture = new PictureBox { Dock = DockStyle.Fill, SizeMode = PictureBoxSizeMode.Zoom };
            preview.Controls.Add(picture);
            preview.FormClosed += delegate { if (picture.Image != null) picture.Image.Dispose(); };
        }
        var previous = picture.Image;
        using (var stream = new MemoryStream(png))
        using (var image = Image.FromStream(stream)) picture.Image = new Bitmap(image);
        if (previous != null) previous.Dispose();
        preview.Show();
        preview.WindowState = FormWindowState.Normal;
        preview.Activate();
    }

    private static bool Matches(byte[] proof, string prefix, byte[] nonce, byte[] digest)
    {
        using (var mac = new HMACSHA256(key))
        {
            var expected = mac.ComputeHash(Encoding.ASCII.GetBytes(prefix).Concat(nonce).Concat(digest).ToArray());
            int diff = 0;
            for (int i = 0; i < expected.Length; ++i) diff |= expected[i] ^ proof[i];
            return diff == 0;
        }
    }

    private static void Handle(NetworkStream stream, Control ui)
    {
        var nonce = new byte[32];
        using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(nonce);
        stream.Write(nonce, 0, nonce.Length);
        var proof = new byte[32];
        for (int offset = 0; offset < proof.Length; )
        {
            int count = stream.Read(proof, offset, proof.Length - offset);
            if (count == 0) return;
            offset += count;
        }
        bool approved = Authorized();
        if (!Matches(proof, "pi-clipboard-v1:", nonce, new byte[0]))
        {
            // No paths or image bytes are accepted from the remote host.
            var cached = Recent.Find(item => Matches(proof, "pi-preview-v1:", nonce, item.Digest));
            if (cached == null) return;
            if (PreviewDelay.IsRunning && PreviewDelay.ElapsedMilliseconds < 1000) { stream.WriteByte((byte)'E'); return; }
            PreviewDelay.Restart();
            ui.Invoke(new Action(() => ShowImage(cached.Png)));
            stream.WriteByte((byte)'O');
            return;
        }
        char status = 'E';
        var png = (byte[])ui.Invoke(new Func<byte[]>(() => Capture(approved, out status)));
        stream.WriteByte((byte)status);
        if (png == null) return;
        stream.Write(png, 0, png.Length);
        if (!approved) Grant.Restart();
        using (var sha = SHA256.Create())
        {
            var digest = sha.ComputeHash(png);
            Recent.RemoveAll(item => digest.SequenceEqual(item.Digest));
            Recent.Add(new SharedImage { Digest = digest, Png = png });
            while (Recent.Count > 16 || Recent.Sum(item => item.Png.Length) > 64 * 1024 * 1024) Recent.RemoveAt(0);
        }
    }

    private static void Serve(Control ui)
    {
        while (true)
        {
            try
            {
                using (var client = Listener.AcceptTcpClient())
                {
                    client.ReceiveTimeout = 4000;
                    client.SendTimeout = 15000;
                    Handle(client.GetStream(), ui);
                }
            }
            catch (IOException) { } // Disconnected tunnel or timeout.
            catch (SocketException) { }
            catch (System.Reflection.TargetInvocationException) { } // Clipboard busy or unavailable.
            catch (ObjectDisposedException) { return; }
        }
    }

    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        try
        {
            string root = AppDomain.CurrentDomain.BaseDirectory;
            host = File.ReadAllText(Path.Combine(root, "host.txt")).Trim();
            key = ProtectedData.Unprotect(File.ReadAllBytes(Path.Combine(root, "peer.bin")),
                Encoding.UTF8.GetBytes(host), DataProtectionScope.CurrentUser);
            if (key.Length != 32) throw new InvalidDataException();
            Listener.ExclusiveAddressUse = true;
            Listener.Start(4);
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Pi Clipboard: startup failed");
            return;
        }
        using (var ui = new Control())
        using (var menu = new ContextMenuStrip())
        using (var tray = new NotifyIcon { Icon = SystemIcons.Application, Text = "Pi Clipboard", ContextMenuStrip = menu })
        {
            menu.Items.Add(host).Enabled = false;
            menu.Items.Add("退出并撤销授权", null, delegate { Application.Exit(); });
            tray.Visible = true;
            var handle = ui.Handle; // Create the STA dispatch target before accepting requests.
            var worker = new Thread(() => Serve(ui)) { IsBackground = true };
            worker.Start();
            Application.Run();
            tray.Visible = false;
        }
    }
}
