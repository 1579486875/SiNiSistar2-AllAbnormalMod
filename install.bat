@echo off
title SiNiSistar 2 - AllAbnormalMod Installer

set "PS_EXE="
for %%I in (powershell.exe) do set "PS_EXE=%%~$PATH:I"
if not defined PS_EXE if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not defined PS_EXE goto :nopwsh

if not exist "%~dp0install.ps1" goto :missing

"%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
set "PS_EXIT=%errorlevel%"
echo.
if not "%PS_EXIT%"=="0" (
    chcp 65001 >nul
    echo ============================================================
    echo   [提示] 安装未完成或途中遇到报错（退出码 %PS_EXIT%）
    echo.
    echo   如果窗口一启动就报控制台输出错误：
    echo     请在文件夹空白处按住 Shift+右键，选「在终端中打开」
    echo     或「在此处打开 PowerShell 窗口」，然后执行：
    echo     powershell -NoProfile -ExecutionPolicy Bypass -File ".\install.ps1"
    echo.
    echo   也可以按 README.md 里的「手动安装」步骤直接复制文件。
    echo ============================================================
    echo.
)
pause
exit /b %PS_EXIT%

:nopwsh
chcp 65001 >nul
echo.
echo ============================================================
echo   【装不了】找不到 Windows PowerShell
echo ============================================================
echo.
echo   安装器依赖系统自带的 powershell.exe，但未在系统目录或 PATH 中找到。
echo   你可以直接按 README.md 里的「手动安装」步骤复制文件：
echo.
echo     ModData\version.dll 与 ModData\MelonLoader\ -> 游戏根目录
echo     ModData\Mods\AllAbnormalMod.dll           -> 游戏目录\Mods\
echo     ModData\Localize\ZH_CN\                  -> 游戏目录\Mod\Localize\ZH_CN\
echo.
echo ============================================================
echo.
pause
exit /b 1

:missing
chcp 65001 >nul
echo.
echo ============================================================
echo   【装不了】找不到 install.ps1
echo ============================================================
echo.
echo   安装器要两个文件放在同一个文件夹里：
echo.
echo       install.bat    你双击的这个
echo       install.ps1    真正干活的脚本
echo.
echo   现在这个文件夹里只有 install.bat，install.ps1 不见了。
echo.
echo   当前位置：
echo       %~dp0
echo.
echo   ---------- 常见原因 ----------
echo.
echo   1) 杀毒软件把它删了
echo.
echo      以 .ps1 结尾的脚本经常被误判成病毒。去杀毒软件的
echo      「隔离区 / 保护历史 / 恢复」里看看，有的话还原出来。
echo.
echo   2) 没解压，直接在压缩包里双击
echo.
echo      必须先把整个压缩包解压成文件夹，再运行。
echo      在压缩包的预览窗口里双击，系统只会临时解出你点的那一个。
echo.
echo   3) 只把 install.bat 单独拖出来了
echo.
echo      要整个文件夹一起拿，不能只拖一个文件。
echo.
echo   ---------- 怎么办 ----------
echo.
echo   把压缩包重新解压到一个新文件夹，比如：
echo       D:\SiNiSistar2-Mod
echo.
echo   解开后确认里面 install.bat 和 install.ps1 两个都在，
echo   再双击 install.bat。
echo.
echo   如果解压后 install.ps1 还是会消失，那就是杀毒软件干的：
echo   先把整个文件夹加进杀毒软件的白名单，再解压一次。
echo.
echo ============================================================
echo.
pause
exit /b 1
