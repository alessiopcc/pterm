//! Microsoft's ConPTY (conpty.dll + OpenConsole.exe, x64), from the
//! Microsoft.Windows.Console.ConPTY NuGet package, embedded into pterm.exe.
//! See README.md in this folder for the source and how to update.

pub const version = "1.25.261109001";
pub const conpty_dll = @embedFile("conpty.dll");
pub const open_console_exe = @embedFile("OpenConsole.exe");
pub const license = @embedFile("LICENSE.txt");
