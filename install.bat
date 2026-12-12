@echo off
chcp 65001 >nul
title SiNiSistar 2 - AllAbnormalMod Installer

if not exist "%~dp0install.ps1" goto :missing

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
echo.
pause
exit /b 0

:missing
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
