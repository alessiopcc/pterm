# ConPTY

`conpty.dll` and `OpenConsole.exe` (x64) from Microsoft's
[Microsoft.Windows.Console.ConPTY](https://www.nuget.org/packages/Microsoft.Windows.Console.ConPTY)
package, version 1.25.261109001 (nupkg SHA-256
`3d77f535df848e44225c2a8912ac844fecb23f3057732b639f3034b587496f09`), MIT licensed
(see `LICENSE.txt`).

pterm embeds both and writes them to `%LOCALAPPDATA%\pterm\conpty\<version>\` on
first use, then creates its pseudoconsoles with this ConPTY instead of the one
built into Windows. The built-in one drops mouse-mode requests a program makes
before switching its console to VT input, so such programs never get wheel or
click reports.

To update: download the nupkg, take `runtimes/win-x64/native/conpty.dll` and
`build/native/runtimes/x64/OpenConsole.exe`, and change `version` in `embed.zig`
(the folder name changes with it, so running pterms keep their files).
