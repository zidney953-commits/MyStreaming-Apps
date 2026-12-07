"""Analisis hasil uji kinerja MyStreaming (latensi & kuota).

Pemakaian:  python analyze.py [folder_results]
Membaca events.csv, display.csv, sessions.csv lalu menulis:
  summary.csv, stats.txt, latency_box.png, tradeoff.png
Latensi (ms) = (t_tampil_klien + offset) - t_kejadian, offset = jam server - jam klien.
"""
import csv
import math
import os
import sys
from collections import defaultdict

import numpy as np
from scipy import stats

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

DIR = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "results")
QUOTA_MONTH = 500_000          # kuota acuan: Supabase Edge Functions paket Free / bulan
HOURS_MONTH = 30 * 24
QUOTA_HOUR = QUOTA_MONTH / HOURS_MONTH  # = 694,4 permintaan per jam untuk satu klien
EDGE_MAX_S = 150               # batas durasi satu pemanggilan Edge Function paket Free (detik)
PUSH_CONN_HOUR = math.ceil(3600 / EDGE_MAX_S)  # = 24 koneksi per jam
MECH = ["poll1", "poll5", "poll15", "sse", "ws"]
LABEL = {"poll1": "Polling 1 s", "poll5": "Polling 5 s", "poll15": "Polling 15 s",
         "sse": "SSE", "ws": "WebSocket"}


def read(name):
    with open(os.path.join(DIR, name), newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


events = {(r["session_id"], int(r["seq"])): int(r["t_event"]) for r in read("events.csv")}
sessions = {r["session_id"]: r for r in read("sessions.csv")}
# Sesi yang dikeluarkan beserta alasannya (misalnya percobaan yang dihentikan lalu diulang).
if os.path.exists(os.path.join(DIR, "excluded_sessions.csv")):
    for r in read("excluded_sessions.csv"):
        sessions.pop(r["session_id"], None)
lat = defaultdict(list)       # (platform, network, mech) -> latensi tampil
lat_net = defaultdict(list)   # latensi hingga data diterima (tanpa render)
for r in read("display.csv"):
    s = sessions.get(r["session_id"])
    key_ev = (r["session_id"], int(r["seq"]))
    if not s or key_ev not in events:
        continue
    off = int(float(r["offset_ms"]))
    k = (s["platform"], s["network"], s["mechanism"])
    lat[k].append(int(r["t_display_client"]) + off - events[key_ev])
    lat_net[k].append(int(r["t_received_client"]) + off - events[key_ev])

sess_by = defaultdict(list)
for s in sessions.values():
    sess_by[(s["platform"], s["network"], s["mechanism"])].append(s)

rows = []
for k in sorted(sess_by, key=lambda k: (k[0], k[1], MECH.index(k[2]) if k[2] in MECH else 9)):
    ss = sess_by[k]
    x = np.array(lat.get(k, []), dtype=float)
    xn = np.array(lat_net.get(k, []), dtype=float)
    n_ev = sum(int(s["n_events"]) for s in ss)
    n_rx = sum(int(s["events_received"]) for s in ss)
    req = np.array([int(s["requests"]) for s in ss], dtype=float)
    dur_min = np.array([int(s["duration_ms"]) / 60000 for s in ss])
    per_min = req / dur_min
    # Proyeksi 1 jam pemantauan terus-menerus.
    # Polling: laju tunak = (permintaan - 1) / durasi, karena permintaan pertama dikirim
    # segera saat sesi dimulai. Push: jumlah koneksi per sesi x 24, karena satu koneksi
    # lewat Edge Function hanya bertahan <= 150 detik sehingga harus disambung ulang.
    if k[2].startswith("poll"):
        per_hour = float(np.mean((req - 1) / dur_min) * 60)
    else:
        per_hour = float(np.mean(req) * PUSH_CONN_HOUR)
    msg = np.array([int(s["messages"]) for s in ss], dtype=float)
    rows.append({
        "platform": k[0], "network": k[1], "mechanism": k[2], "sessions": len(ss),
        "events": n_ev, "received": n_rx, "lost_pct": round(100 * (n_ev - n_rx) / n_ev, 2),
        "mean": round(float(x.mean()), 1), "median": round(float(np.median(x)), 1),
        "p95": round(float(np.percentile(x, 95)), 1), "sd": round(float(x.std(ddof=1)), 1),
        "median_receive": round(float(np.median(xn)), 1),
        "render_median": round(float(np.median(x - xn)), 1),
        "req_per_session": round(float(req.mean()), 2), "req_per_min": round(float(per_min.mean()), 2),
        "req_per_hour": round(per_hour, 1),
        "quota_pct": round(100 * per_hour / QUOTA_HOUR, 2),
        "clients_within_quota": round(QUOTA_HOUR / per_hour, 1),
        "messages_per_session": round(float(msg.mean()), 1),
        "messages_per_min": round(float((msg / dur_min).mean()), 1),
        "reconnects": sum(int(s["reconnects"]) for s in ss),
    })

with open(os.path.join(DIR, "summary.csv"), "w", newline="", encoding="utf-8") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
    w.writeheader()
    w.writerows(rows)


def dunn_holm(groups, names):
    """Uji lanjut Dunn (koreksi Holm) setelah Kruskal-Wallis."""
    allx = np.concatenate(groups)
    ranks = stats.rankdata(allx)
    n = len(allx)
    _, counts = np.unique(allx, return_counts=True)
    tie = np.sum(counts ** 3 - counts) / (12 * (n - 1))
    idx, mean_r = 0, []
    for g in groups:
        mean_r.append(ranks[idx: idx + len(g)].mean())
        idx += len(g)
    out = []
    for i in range(len(groups)):
        for j in range(i + 1, len(groups)):
            se = math.sqrt((n * (n + 1) / 12 - tie) * (1 / len(groups[i]) + 1 / len(groups[j])))
            z = (mean_r[i] - mean_r[j]) / se
            out.append([names[i], names[j], z, 2 * (1 - stats.norm.cdf(abs(z)))])
    out.sort(key=lambda r: r[3])
    m = len(out)
    prev = 0
    for k, r in enumerate(out):
        adj = min(1.0, max(prev, r[3] * (m - k)))
        r.append(adj)
        prev = adj
    return out


lines = []
for plat_net in sorted({(k[0], k[1]) for k in lat}):
    names = [m for m in MECH if (plat_net + (m,)) in lat]
    groups = [np.array(lat[plat_net + (m,)], dtype=float) for m in names]
    if len(groups) < 2:
        continue
    lines.append(f"== Platform {plat_net[0]}, jaringan {plat_net[1]}")
    for m, g in zip(names, groups):
        sw = stats.shapiro(g[:5000])
        lines.append(f"  Shapiro-Wilk {LABEL[m]}: W={sw.statistic:.4f}, p={sw.pvalue:.3g}, n={len(g)}")
    lev = stats.levene(*groups)
    lines.append(f"  Levene: W={lev.statistic:.2f}, p={lev.pvalue:.3g}")
    kw = stats.kruskal(*groups)
    lines.append(f"  Kruskal-Wallis: H={kw.statistic:.1f}, df={len(groups) - 1}, p={kw.pvalue:.3g}")
    for a, b, z, p, padj in dunn_holm(groups, names):
        lines.append(f"  Dunn {LABEL[a]} vs {LABEL[b]}: z={z:.2f}, p_Holm={padj:.3g}")
# Perbandingan antarplatform per mekanisme (jika data dua platform tersedia).
plats = sorted({k[0] for k in lat})
if len(plats) >= 2:
    lines.append("== Antarplatform (Mann-Whitney U, jaringan normal)")
    for m in MECH:
        a, b = lat.get((plats[0], "normal", m)), lat.get((plats[1], "normal", m))
        if a and b:
            mw = stats.mannwhitneyu(a, b)
            lines.append(f"  {LABEL[m]} {plats[0]} vs {plats[1]}: U={mw.statistic:.0f}, p={mw.pvalue:.3g}")
with open(os.path.join(DIR, "stats.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")

# ------------------------------------------------------------------ grafik
plt.rcParams.update({"font.family": "Arial", "font.size": 9})
for plat in plats:
    keys = [(plat, "normal", m) for m in MECH if (plat, "normal", m) in lat]
    if not keys:
        continue
    fig, ax = plt.subplots(figsize=(3.4, 2.4), dpi=300)
    ax.boxplot([lat[k] for k in keys], tick_labels=[LABEL[k[2]].replace("Polling ", "Poll ") for k in keys],
               showfliers=False, medianprops={"color": "#7C3AED"})
    ax.set_yscale("log")
    ax.set_ylabel("Latensi pembaruan (ms, log)")
    ax.tick_params(axis="x", labelsize=7)
    ax.grid(axis="y", alpha=0.3)
    fig.tight_layout()
    fig.savefig(os.path.join(DIR, f"latency_box_{plat}.png"))
    plt.close(fig)

# Boxplot berdampingan antarplatform (jaringan normal)
if len(plats) > 1:
    pcol = {"web": "#2563EB", "android": "#DB2777", "tablet": "#059669"}
    fig, ax = plt.subplots(figsize=(3.4, 2.5), dpi=300)
    width = 0.8 / len(plats)
    handles = []
    for j, plat in enumerate(plats):
        ms = [m for m in MECH if (plat, "normal", m) in lat]
        pos = [MECH.index(m) + (j - (len(plats) - 1) / 2) * width for m in ms]
        bp = ax.boxplot([lat[(plat, "normal", m)] for m in ms], positions=pos, widths=width * 0.85,
                        showfliers=False, patch_artist=True,
                        medianprops={"color": "black", "linewidth": 0.8},
                        boxprops={"facecolor": pcol.get(plat, "#999999"), "alpha": 0.55, "linewidth": 0.6},
                        whiskerprops={"linewidth": 0.6}, capprops={"linewidth": 0.6})
        handles.append((bp["boxes"][0], plat.capitalize()))
    ax.set_xticks(range(len(MECH)))
    ax.set_xticklabels([LABEL[m].replace("Polling ", "Poll ") for m in MECH], fontsize=7)
    ax.set_yscale("log")
    ax.set_ylabel("Latensi pembaruan (ms, log)")
    ax.grid(axis="y", alpha=0.3)
    ax.legend([h for h, _ in handles], [n for _, n in handles], fontsize=7, loc="upper right", frameon=False)
    fig.tight_layout()
    fig.savefig(os.path.join(DIR, "latency_box.png"))
    plt.close(fig)

fig, ax = plt.subplots(figsize=(3.4, 2.6), dpi=300)
colors = {"poll1": "#2563EB", "poll5": "#3B82F6", "poll15": "#93C5FD", "sse": "#7C3AED", "ws": "#DB2777"}
marks = {"web": "o", "android": "s", "tablet": "^"}
# posisi label (titik offset, perataan) agar SSE dan WebSocket yang berdekatan tidak bertumpuk
offs = {"poll1": ((-6, 5), "right"), "poll5": ((6, 2), "left"), "poll15": ((-7, -9), "right"),
        "sse": ((7, -8), "left"), "ws": ((7, 3), "left")}
ys = []
labelled = set()
for r in rows:
    if r["network"] != "normal":
        continue
    ys.append(r["p95"])
    ax.scatter(r["req_per_hour"], r["p95"], color=colors[r["mechanism"]], edgecolor="black", linewidth=0.4,
               marker=marks.get(r["platform"], "o"), s=30, zorder=3)
    # label setiap mekanisme cukup sekali (pada titik web); platform dibedakan dengan bentuk titik
    if r["mechanism"] in labelled or (len(plats) > 1 and r["platform"] != "web"):
        continue
    labelled.add(r["mechanism"])
    name = LABEL[r["mechanism"]].replace("Polling ", "Poll ")
    (dx, dy), ha = offs[r["mechanism"]]
    ax.annotate(name, (r["req_per_hour"], r["p95"]), textcoords="offset points", xytext=(dx, dy), ha=ha,
                fontsize=6.5)
ax.set_xscale("log")
ax.set_yscale("log")
ax.set_xlim(8, 12000)
ax.set_ylim(min(ys) / 2.5, max(ys) * 3)
ax.axvline(QUOTA_HOUR, color="#EF4444", ls="--", lw=1)
ax.text(QUOTA_HOUR * 1.12, (min(ys) * max(ys)) ** 0.5 / 6, "batas kuota\n694/jam", color="#EF4444", fontsize=6.5,
        ha="left", va="center")
if len(plats) > 1:
    from matplotlib.lines import Line2D
    ax.legend([Line2D([], [], marker=marks.get(p_, "o"), color="w", markerfacecolor="#9CA3AF",
                      markeredgecolor="black", markersize=5) for p_ in plats],
              [p_.capitalize() for p_ in plats], fontsize=6.5, loc="upper right", frameon=False)
ax.set_xlabel("Permintaan per jam per klien (log)")
ax.set_ylabel("Latensi P95 (ms, log)")
ax.grid(alpha=0.3)
fig.tight_layout()
fig.savefig(os.path.join(DIR, "tradeoff.png"))
plt.close(fig)

for r in rows:
    print({k: r[k] for k in ("platform", "network", "mechanism", "events", "lost_pct", "mean", "median",
                             "p95", "sd", "render_median", "req_per_min", "req_per_hour", "quota_pct")})
print("\n".join(lines))
