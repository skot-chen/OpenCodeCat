# Build OpenCodeCat.exe for Windows with the C# compiler that ships with Windows (.NET Framework 4.x).
# No downloads. Usage: powershell -ExecutionPolicy Bypass -File windows\build.ps1 [-NoTests]
param([switch]$NoTests)
$ErrorActionPreference = 'Stop'
$fw = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319"
$csc = "$fw\csc.exe"
$wpf = "$fw\WPF"
$here = $PSScriptRoot
$out = Join-Path $here 'bin'
New-Item -ItemType Directory -Force $out | Out-Null
$refs = @("$wpf\PresentationFramework.dll", "$wpf\PresentationCore.dll", "$wpf\WindowsBase.dll", "$fw\System.Xaml.dll",
  "$fw\System.Web.Extensions.dll", "$fw\System.Windows.Forms.dll", "$fw\System.Drawing.dll", "$fw\System.Net.Http.dll",
  "$fw\System.Core.dll") | ForEach-Object { "/r:$_" }
$common = @('/nologo', '/optimize+', '/warn:4', '/nowarn:1607', '/codepage:65001')

if (-not $NoTests) {
  & $csc @common /target:exe "/out:$out\Tests.exe" @refs "$here\Core.cs" "$here\Tests.cs"
  if ($LASTEXITCODE -ne 0) { exit 1 }
  & "$out\Tests.exe"; if ($LASTEXITCODE -ne 0) { exit 1 }
}

$frames = "$here\..\Sources\opencode-usage-widget\CatFrames"
$res = @("/resource:$here\app.ico,OpenCodeCat.app.ico") + (0..4 | ForEach-Object { "/resource:$frames\frame$_.png,OpenCodeCat.frame$_.png" })
& $csc @common /target:winexe "/out:$out\OpenCodeCat.exe" "/win32icon:$here\app.ico" @refs @res "$here\Core.cs" "$here\App.cs"
if ($LASTEXITCODE -ne 0) { exit 1 }
"built $out\OpenCodeCat.exe"
