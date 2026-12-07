@echo off
rem Menjalankan server uji kinerja MyStreaming (port 4000).
rem Hasil CSV tersimpan di folder results\ di sebelah berkas ini.
cd /d "%~dp0"
where node >nul 2>nul
if errorlevel 1 (
  echo Node.js belum terpasang. Unduh dari https://nodejs.org lalu jalankan lagi.
  pause
  exit /b 1
)
if not exist node_modules\ws (
  echo Memasang pustaka ws...
  call npm install
)
echo.
echo Biarkan jendela ini terbuka selama pengujian. Tekan Ctrl+C untuk berhenti.
echo.
node server.js
pause
