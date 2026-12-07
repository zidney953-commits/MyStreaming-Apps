# Uji kinerja MyStreaming (latensi & kuota)

Perangkat uji untuk penelitian *Dashboard Notifikasi Live Streaming dengan Flutter (Dart):
Evaluasi Code Sharing, Quota, dan Latensi Pembaruan*. Server uji mengirim kejadian live
streaming lewat **polling 1/5/15 s**, **Server-Sent Events (SSE)**, dan **WebSocket**; aplikasi
MyStreaming mencatat kapan setiap kejadian tampil di layar, dan server menghitung jumlah
permintaan (kuota).

| Berkas | Isi |
|---|---|
| `server.js` | Server uji (Node.js `http` + pustaka `ws`), port 4000 |
| `jalankan_server.bat` | Menjalankan server uji di Windows (klik dua kali) |
| `analyze.py` | Statistik (rata-rata, median, P95, Kruskal–Wallis, Dunn) + grafik |
| `run_web_bench.sh` | Menjalankan uji klien web otomatis di Chrome headless |
| `results/` | CSV hasil uji: `events.csv`, `display.csv`, `sessions.csv` |

Satu sesi = 100 kejadian dengan selang 600 ms (±60 detik). Latensi =
(t_tampil + offset) − t_kejadian, dengan offset jam diukur memakai algoritma Cristian
(5 pertukaran waktu ke `/time`).

## Menjalankan uji di HP/tablet Android

1. Pasang APK **MyStreaming v2.6.11,26** atau yang lebih baru.
2. Di laptop, jalankan server uji: klik dua kali `jalankan_server.bat`
   (atau `npm install` lalu `node server.js` di folder `bench`).
   Jika Windows Firewall bertanya, izinkan Node.js di **jaringan pribadi**.
3. Catat alamat yang tampil, misalnya `http://192.168.100.178:4000`.
   HP dan laptop harus berada di Wi-Fi yang sama.
4. Di HP: **Pengaturan → Uji kinerja (penelitian)**.
   - Alamat server uji: alamat dari langkah 3
   - Ulangan `10`, Kejadian/sesi `100`, Interval `600`
   - Pilih **Jaringan normal**, tekan **Mulai uji**. Biarkan layar menyala dan aplikasi
     tetap terbuka (±55 menit untuk 50 sesi).
5. Setelah selesai, pilih **Emulasi seluler**, ubah Ulangan menjadi `5`, lalu jalankan lagi
   (±28 menit).
6. Ulangi langkah 4–5 di tablet bila ingin data tablet. Aplikasi otomatis mencatat
   platform `tablet` jika sisi terpendek layar ≥ 600 dp.

Hasil Android ditambahkan ke CSV yang sama di `results/`, bersama hasil web.

## Menganalisis hasil

```powershell
python -m pip install numpy scipy matplotlib
python analyze.py results
```

Keluaran di `results/`: `summary.csv` (latensi dan kuota per platform–jaringan–mekanisme),
`stats.txt` (Shapiro–Wilk, Levene, Kruskal–Wallis, Dunn-Holm, Mann–Whitney antarplatform),
`latency_box_<platform>.png`, dan `tradeoff.png`.

Kuota acuan: Supabase Edge Functions paket Free, 500.000 pemanggilan/bulan
(≈ 694 permintaan/jam untuk satu klien yang memantau terus-menerus).

## Menjalankan ulang uji web

Butuh build web dengan base href `/`, disajikan di port 8800:

```powershell
flutter build web --release
python -m http.server 8800 --directory build/web
```

Lalu, di Git Bash: `bash bench/run_web_bench.sh 10 5` (10 ulangan normal, 5 ulangan seluler).
