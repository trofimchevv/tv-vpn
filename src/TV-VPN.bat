@echo off
chcp 65001 >nul
title Aegis VPN - LG TV
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0TV-VPN.ps1" %*
