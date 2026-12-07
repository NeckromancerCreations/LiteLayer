using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

static class Launcher {
  [STAThread] static void Main() {
    try {
      string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "LiteLayer");
      Directory.CreateDirectory(dir);
      string script = Path.Combine(dir, "LiteLayer.ps1");
      using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("LiteLayer.ps1"))
      using (FileStream f = File.Create(script)) s.CopyTo(f);
      Process.Start(new ProcessStartInfo("powershell.exe",
        "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + script + "\"") { UseShellExecute = false, CreateNoWindow = true });
    } catch (Exception ex) { MessageBox.Show(ex.Message, "LiteLayer"); }
  }
}
