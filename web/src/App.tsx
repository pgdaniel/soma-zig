import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  cmd,
  coverUrl,
  eqCmd,
  getChannels,
  getEq,
  getLibrary,
  getStatus,
  type Channel,
  type Eq,
  type Library,
  type Status,
  type Track,
} from "./api";

type Tab = "radio" | "library" | "eq";

export function App() {
  const [tab, setTab] = useState<Tab>(() => (localStorage.getItem("soma.tab") as Tab) || "radio");
  const [status, setStatus] = useState<Status | null>(null);
  const [statusAt, setStatusAt] = useState(0);
  const [online, setOnline] = useState(true);
  const [channels, setChannels] = useState<Channel[]>([]);
  const [library, setLibrary] = useState<Library | null>(null);
  const [error, setError] = useState("");

  const refresh = useCallback(async () => {
    try {
      const s = await getStatus();
      setStatus(s);
      setStatusAt(performance.now());
      setOnline(true);
    } catch {
      setOnline(false);
    }
  }, []);

  // Poll status; channels arrive once the player has fetched them.
  useEffect(() => {
    refresh();
    const t = setInterval(refresh, 1000);
    return () => clearInterval(t);
  }, [refresh]);

  useEffect(() => {
    if (channels.length > 0) return;
    let stop = false;
    const load = async () => {
      try {
        const c = await getChannels();
        if (!stop && c.length > 0) setChannels(c);
        else if (!stop) setTimeout(load, 2000);
      } catch {
        if (!stop) setTimeout(load, 2000);
      }
    };
    load();
    return () => {
      stop = true;
    };
  }, [channels.length]);

  const loadLibrary = useCallback(async () => {
    try {
      const lib = await getLibrary();
      setLibrary(lib);
      if (lib.scanning) setTimeout(loadLibrary, 1500);
    } catch {
      /* retried on next tab visit */
    }
  }, []);
  useEffect(() => {
    loadLibrary();
  }, [loadLibrary]);

  useEffect(() => localStorage.setItem("soma.tab", tab), [tab]);

  const send = useCallback(
    async (line: string) => {
      try {
        await cmd(line);
        setError("");
      } catch (e) {
        setError(e instanceof Error ? e.message : String(e));
      }
      // The player applies commands within ~50 ms.
      setTimeout(refresh, 120);
    },
    [refresh],
  );

  return (
    <div className="app">
      <header className="top">
        <div className="brand">
          <span className="logo">◉</span> soma
        </div>
        <nav className="tabs">
          <button className={tab === "radio" ? "on" : ""} onClick={() => setTab("radio")}>
            Radio
          </button>
          <button className={tab === "library" ? "on" : ""} onClick={() => setTab("library")}>
            Library
          </button>
          <button className={tab === "eq" ? "on" : ""} onClick={() => setTab("eq")}>
            EQ
          </button>
        </nav>
        <div className={`conn ${online ? "ok" : "bad"}`} title={online ? "Connected" : "Can't reach soma"} />
      </header>

      <main className="content">
        {tab === "radio" ? (
          <RadioView channels={channels} status={status} send={send} />
        ) : tab === "eq" ? (
          <EqView />
        ) : (
          <LibraryView library={library} status={status} send={send} onRescan={() => send("rescan").then(() => setTimeout(loadLibrary, 300))} />
        )}
      </main>

      <NowPlaying status={status} statusAt={statusAt} channels={channels} send={send} error={error} />
    </div>
  );
}

// ------------------------------------------------------------------
// Radio
// ------------------------------------------------------------------
type Sort = "default" | "listeners" | "genre";

function RadioView({ channels, status, send }: { channels: Channel[]; status: Status | null; send: (l: string) => void }) {
  const [q, setQ] = useState("");
  const [sort, setSort] = useState<Sort>(() => (localStorage.getItem("soma.sort") as Sort) || "default");
  useEffect(() => localStorage.setItem("soma.sort", sort), [sort]);

  const shown = useMemo(() => {
    const needle = q.trim().toLowerCase();
    let list = channels.filter(
      (c) => !needle || [c.title, c.genre, c.description, c.dj].some((s) => s.toLowerCase().includes(needle)),
    );
    if (sort === "listeners") list = [...list].sort((a, b) => Number(b.listeners) - Number(a.listeners));
    if (sort === "genre") list = [...list].sort((a, b) => a.genre.localeCompare(b.genre));
    return list;
  }, [channels, q, sort]);

  const active = status?.source === "radio" ? status.channel_id : "";

  if (channels.length === 0) return <Empty>Loading SomaFM channels…</Empty>;

  return (
    <>
      <div className="toolbar">
        <input className="search" placeholder="Search channels" value={q} onChange={(e) => setQ(e.target.value)} />
        <select value={sort} onChange={(e) => setSort(e.target.value as Sort)}>
          <option value="default">Default order</option>
          <option value="listeners">Most listeners</option>
          <option value="genre">Genre</option>
        </select>
      </div>
      <ul className="channels">
        {shown.map((c) => (
          <li key={c.id}>
            <button className={`channel ${c.id === active ? "active" : ""}`} onClick={() => send(`play ${c.id}`)}>
              <img src={c.image} alt="" loading="lazy" />
              <div className="meta">
                <div className="title">
                  {c.title}
                  {c.id === active && <span className="eq" aria-label="playing" />}
                </div>
                <div className="sub">
                  {c.genre.replaceAll("|", " · ")} · {c.listeners} listening
                </div>
                <div className="desc">{c.description}</div>
              </div>
            </button>
          </li>
        ))}
      </ul>
    </>
  );
}

// ------------------------------------------------------------------
// Library
// ------------------------------------------------------------------
function LibraryView({
  library,
  status,
  send,
  onRescan,
}: {
  library: Library | null;
  status: Status | null;
  send: (l: string) => void;
  onRescan: () => void;
}) {
  const [cwd, setCwd] = useState(() => localStorage.getItem("soma.cwd") ?? "");
  const [q, setQ] = useState("");
  useEffect(() => localStorage.setItem("soma.cwd", cwd), [cwd]);

  const files = library?.files ?? [];
  const { dirs, here } = useMemo(() => {
    const prefix = cwd ? cwd + "/" : "";
    const dirs = new Map<string, number>();
    const here: Track[] = [];
    for (const f of files) {
      if (!f.path.startsWith(prefix)) continue;
      const rest = f.path.slice(prefix.length);
      const slash = rest.indexOf("/");
      if (slash < 0) here.push(f);
      else {
        const d = rest.slice(0, slash);
        dirs.set(d, (dirs.get(d) ?? 0) + 1);
      }
    }
    return { dirs: [...dirs.entries()].sort((a, b) => a[0].localeCompare(b[0])), here };
  }, [files, cwd]);

  const results = useMemo(() => {
    const needle = q.trim().toLowerCase();
    if (!needle) return null;
    return files.filter((f) => [f.path, f.title, f.artist, f.album].some((s) => s.toLowerCase().includes(needle))).slice(0, 300);
  }, [files, q]);

  if (!library) return <Empty>Loading library…</Empty>;
  if (files.length === 0)
    return (
      <Empty>
        {library.scanning ? "Scanning music…" : `No music found in ${library.root || "~/Music"}.`}
        <button className="ghost" onClick={onRescan}>
          Rescan
        </button>
      </Empty>
    );

  const current = status?.source === "file" ? status.file : "";
  const crumbs = cwd ? cwd.split("/") : [];

  return (
    <>
      <div className="toolbar">
        <input className="search" placeholder={`Search ${files.length} tracks`} value={q} onChange={(e) => setQ(e.target.value)} />
        <button className="ghost" onClick={onRescan} title="Rescan music folder">
          {library.scanning ? "Scanning…" : "Rescan"}
        </button>
      </div>

      {results ? (
        <ul className="files">
          {results.length === 0 && <li className="none">No matches</li>}
          {results.map((f) => (
            <FileRow key={f.path} t={f} showWhere active={f.path === current} onPlay={() => send(`file ${f.path}`)} />
          ))}
        </ul>
      ) : (
        <>
          <div className="crumbs">
            <button onClick={() => setCwd("")}>Music</button>
            {crumbs.map((c, i) => (
              <span key={i}>
                <span className="sep">/</span>
                <button onClick={() => setCwd(crumbs.slice(0, i + 1).join("/"))}>{c}</button>
              </span>
            ))}
            <button className="play-all" onClick={() => send(cwd ? `file ${cwd}` : "file")}>
              ▶ Play all
            </button>
          </div>
          <ul className="files">
            {dirs.map(([d, n]) => (
              <li key={d}>
                <button className="row dir" onClick={() => setCwd(cwd ? `${cwd}/${d}` : d)}>
                  <span className="icon">▸</span>
                  <span className="name">{d}</span>
                  <span className="count">{n}</span>
                </button>
              </li>
            ))}
            {here.map((f) => (
              <FileRow key={f.path} t={f} active={f.path === current} onPlay={() => send(`file ${f.path}`)} />
            ))}
          </ul>
        </>
      )}
    </>
  );
}

function FileRow({ t, active, showWhere, onPlay }: { t: Track; active: boolean; showWhere?: boolean; onPlay: () => void }) {
  const slash = t.path.lastIndexOf("/");
  const name = t.path.slice(slash + 1);
  const sub = [t.artist, t.album].filter(Boolean).join(" · ") || (showWhere && slash > 0 ? t.path.slice(0, slash) : "");
  return (
    <li>
      <button className={`row file ${active ? "active" : ""}`} onClick={onPlay}>
        <span className="icon">{active ? <span className="eq" /> : t.track ? <span className="tn">{t.track}</span> : "♪"}</span>
        <span className="name">
          {t.title || prettyName(name)}
          {sub && <span className="dirname">{sub}</span>}
        </span>
        <span className="ext">{name.slice(name.lastIndexOf(".") + 1)}</span>
      </button>
    </li>
  );
}

function prettyName(file: string) {
  return file.replace(/\.[^.]+$/, "").replaceAll("_", " ");
}

// ------------------------------------------------------------------
// Now playing bar
// ------------------------------------------------------------------
function NowPlaying({
  status,
  statusAt,
  channels,
  send,
  error,
}: {
  status: Status | null;
  statusAt: number;
  channels: Channel[];
  send: (l: string) => void;
  error: string;
}) {
  const [, tick] = useState(0);
  useEffect(() => {
    const t = setInterval(() => tick((n) => n + 1), 250);
    return () => clearInterval(t);
  }, []);

  const s = status;
  const active = !!s && (s.playing || s.connecting);
  const isFile = s?.source === "file";
  const isRadio = s?.source === "radio";
  const channel = channels.find((c) => c.id === s?.channel_id);

  // Interpolate position between polls so the bar moves smoothly.
  const pos = s ? Math.min(s.position_ms + (s.playing && !s.paused ? performance.now() - statusAt : 0), s.duration_ms || Infinity) : 0;

  let title = "Nothing playing";
  let subtitle = s?.message ?? "";
  if (isRadio) {
    title = s!.track || s!.channel;
    subtitle = s!.track ? s!.channel : s!.connecting ? "Connecting…" : "";
  } else if (isFile) {
    const slash = s!.file.lastIndexOf("/");
    title = s!.title || prettyName(s!.file.slice(slash + 1));
    const where = [s!.artist, s!.album].filter(Boolean).join(" — ") || (slash > 0 ? s!.file.slice(0, slash) : "");
    subtitle = [where, `${s!.queue_pos + 1} of ${s!.queue_len}`].filter(Boolean).join(" · ");
  }

  const radioStep = (d: number) => {
    if (channels.length === 0) return;
    const i = channels.findIndex((c) => c.id === s?.channel_id);
    const next = channels[(i + d + channels.length) % channels.length];
    send(`play ${next.id}`);
  };

  return (
    <footer className="np">
      {isFile && s!.duration_ms > 0 && (
        <Seek pos={pos} dur={s!.duration_ms} onSeek={(ms) => send(`seek ${Math.round(ms / 1000)}`)} />
      )}
      <div className="np-row">
        <div className="art">
          {isRadio && channel?.image ? (
            <img src={channel.image} alt="" />
          ) : isFile ? (
            <Cover key={s!.file} path={s!.file} />
          ) : (
            <span>◉</span>
          )}
        </div>
        <div className="np-text">
          <div className="np-title">{title}</div>
          <div className="np-sub">
            {error ? <span className="err">{error}</span> : subtitle}
            {isFile && s!.duration_ms > 0 && (
              <span className="time">
                {" "}
                {fmt(pos)} / {fmt(s!.duration_ms)}
              </span>
            )}
          </div>
        </div>
        <div className="controls">
          <button className="ctl" title="Previous" disabled={!active || (isFile && s!.queue_pos === 0)} onClick={() => (isFile ? send("track-prev") : radioStep(-1))}>
            ⏮
          </button>
          {active ? (
            <button className="ctl big" title={s!.paused ? "Resume" : "Pause"} onClick={() => send("pause")}>
              {s!.paused ? "▶" : "⏸"}
            </button>
          ) : (
            <button className="ctl big" title="Play" onClick={() => send("play")}>
              ▶
            </button>
          )}
          <button className="ctl" title="Stop" disabled={!active} onClick={() => send("stop")}>
            ⏹
          </button>
          <button className="ctl" title="Next" disabled={!active || (isFile && s!.queue_pos + 1 >= s!.queue_len)} onClick={() => (isFile ? send("track-next") : radioStep(1))}>
            ⏭
          </button>
        </div>
        <Volume value={s?.volume ?? 0} send={send} />
      </div>
    </footer>
  );
}

function Seek({ pos, dur, onSeek }: { pos: number; dur: number; onSeek: (ms: number) => void }) {
  const [drag, setDrag] = useState<number | null>(null);
  return (
    <input
      className="seek"
      type="range"
      min={0}
      max={dur}
      step={1000}
      value={drag ?? pos}
      style={{ "--pct": `${((drag ?? pos) / dur) * 100}%` } as React.CSSProperties}
      onChange={(e) => setDrag(Number(e.target.value))}
      onPointerUp={() => {
        if (drag !== null) onSeek(drag);
        setDrag(null);
      }}
      onKeyUp={() => {
        if (drag !== null) onSeek(drag);
        setDrag(null);
      }}
    />
  );
}

function Volume({ value, send }: { value: number; send: (l: string) => void }) {
  const [local, setLocal] = useState<number | null>(null);
  const last = useRef(0);
  const v = local ?? value;
  const set = (n: number) => {
    setLocal(n);
    const now = performance.now();
    if (now - last.current > 100) {
      last.current = now;
      send(`vol ${n}`);
    }
  };
  return (
    <div className="vol">
      <button className="ctl small" title="Mute" onClick={() => send("mute")}>
        {v === 0 ? "🔇" : v < 50 ? "🔉" : "🔊"}
      </button>
      <input
        type="range"
        min={0}
        max={100}
        value={v}
        style={{ "--pct": `${v}%` } as React.CSSProperties}
        onChange={(e) => set(Number(e.target.value))}
        onPointerUp={() => {
          if (local !== null) send(`vol ${local}`);
          setTimeout(() => setLocal(null), 400);
        }}
      />
      <span className="vol-n">{v}</span>
    </div>
  );
}

// ------------------------------------------------------------------
// Equalizer
// ------------------------------------------------------------------
const PRESETS: { name: string; gains: number[]; preamp: number }[] = [
  { name: "Flat", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], preamp: 0 },
  { name: "Bass", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0], preamp: -5 },
  { name: "Treble", gains: [0, 0, 0, 0, 0, 0, 1, 3, 5, 6], preamp: -5 },
  { name: "Loudness", gains: [5, 4, 2, 0, -1, -1, 0, 1, 3, 4], preamp: -4 },
  { name: "Vocal", gains: [-2, -2, -1, 0, 2, 3, 3, 2, 0, -1], preamp: -3 },
  { name: "Small speaker", gains: [-6, -4, 0, 2, 2, 1, 0, 1, 2, 2], preamp: -2 },
  // Sony SS-CS5M2 (13 cm woofer, rolls off ~55 Hz; bright tweeter) tuned for
  // The Weeknd: bass where the woofer can play it, less box, vocal presence,
  // tamer hi-hats.
  { name: "SS-CS5 · Weeknd", gains: [1, 4.5, 2.5, -1, -1.5, 0, 1.5, 0.5, -1.5, 0.5], preamp: -4.5 },
];

function hz(f: number) {
  return f >= 1000 ? `${f / 1000}k` : String(f);
}

function db(v: number) {
  return `${v > 0 ? "+" : ""}${v.toFixed(1)}`;
}

function EqView() {
  const [eq, setEq] = useState<Eq | null>(null);
  const [err, setErr] = useState("");
  // Band being dragged: shown locally, sent at most every 80 ms.
  const pending = useRef<Map<string, string>>(new Map());
  const timer = useRef<number | null>(null);

  const load = useCallback(async () => {
    try {
      setEq(await getEq());
      setErr("");
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    }
  }, []);
  useEffect(() => {
    load();
    // The device can change under us (e.g. SOMA_AUDIO_DEVICE fallback).
    const t = setInterval(() => pending.current.size === 0 && timer.current === null && load(), 5000);
    return () => clearInterval(t);
  }, [load]);

  const flush = useCallback(async () => {
    timer.current = null;
    const lines = [...pending.current.values()];
    pending.current.clear();
    for (const line of lines) {
      try {
        setEq(await eqCmd(line));
        setErr("");
      } catch (e) {
        setErr(e instanceof Error ? e.message : String(e));
      }
    }
  }, []);

  // `key` collapses repeated edits of one control into the latest value.
  const send = (key: string, line: string, now = false) => {
    pending.current.set(key, line);
    if (now) {
      if (timer.current !== null) clearTimeout(timer.current);
      flush();
    } else if (timer.current === null) {
      timer.current = window.setTimeout(flush, 80);
    }
  };

  if (!eq) return <Empty>{err ? `Can't load the equalizer: ${err}` : "Loading…"}</Empty>;

  const max = eq.max_db;
  const setBand = (i: number, v: number) => {
    setEq({ ...eq, gains: eq.gains.map((g, j) => (j === i ? v : g)) });
    send(`band ${i}`, `band ${i} ${v}`);
  };
  const setPreamp = (v: number) => {
    setEq({ ...eq, preamp: v });
    send("preamp", `preamp ${v}`);
  };
  const applyPreset = (p: (typeof PRESETS)[number]) => {
    setEq({ ...eq, gains: p.gains, preamp: p.preamp, enabled: true });
    send("bands", `bands ${p.gains.join(" ")}`, true);
    send("preamp", `preamp ${p.preamp}`, true);
    if (!eq.enabled) send("on", "on", true);
  };
  const active = PRESETS.find((p) => p.preamp === eq.preamp && p.gains.every((g, i) => g === eq.gains[i]));

  return (
    <div className={`eq ${eq.enabled ? "" : "off"}`}>
      <div className="eq-head">
        <div className="eq-dev">
          <div className="eq-label">Output device</div>
          <div className="eq-name">{eq.device || "Not opened yet — play something"}</div>
        </div>
        <button
          className={`eq-toggle ${eq.enabled ? "on" : ""}`}
          onClick={() => {
            setEq({ ...eq, enabled: !eq.enabled });
            send("on", eq.enabled ? "off" : "on", true);
          }}
        >
          {eq.enabled ? "On" : "Off"}
        </button>
      </div>

      <EqCurve eq={eq} />

      <div className="eq-presets">
        {PRESETS.map((p) => (
          <button key={p.name} className={active === p ? "on" : ""} onClick={() => applyPreset(p)}>
            {p.name}
          </button>
        ))}
      </div>

      <div className="eq-bands">
        <EqSlider label="Preamp" value={eq.preamp} max={max} onChange={setPreamp} />
        {eq.freqs.map((f, i) => (
          <EqSlider key={f} label={`${hz(f)} Hz`} value={eq.gains[i]} max={max} onChange={(v) => setBand(i, v)} />
        ))}
      </div>

      <p className="eq-note">
        Saved per output device on the player. Lower the preamp if boosted bands distort. AirPlay audio doesn't go through
        this EQ.
      </p>
      {err && <div className="eq-err">{err}</div>}
    </div>
  );
}

function EqSlider({ label, value, max, onChange }: { label: string; value: number; max: number; onChange: (v: number) => void }) {
  // Fill from the 0 dB centre to the thumb.
  const pct = ((value + max) / (2 * max)) * 100;
  const lo = Math.min(50, pct);
  const hi = Math.max(50, pct);
  return (
    <div className="eq-band">
      <span className="eq-f">{label}</span>
      <input
        type="range"
        min={-max}
        max={max}
        step={0.5}
        value={value}
        style={{
          background: `linear-gradient(to right, var(--line) ${lo}%, var(--accent) ${lo}% ${hi}%, var(--line) ${hi}%)`,
        }}
        onChange={(e) => onChange(Number(e.target.value))}
        onDoubleClick={() => onChange(0)}
      />
      <span className="eq-v">{db(value)}</span>
    </div>
  );
}

/** Frequency response of the peaking-filter cascade (same maths as eq.zig). */
function EqCurve({ eq }: { eq: Eq }) {
  const W = 600;
  const H = 120;
  const fs = 44100;
  const fmin = 20;
  const fmax = 20000;
  const range = eq.max_db + 3;
  const coefs = eq.gains.map((g, i) => {
    if (g === 0) return null;
    const A = Math.pow(10, g / 40);
    const w0 = (2 * Math.PI * eq.freqs[i]) / fs;
    const alpha = Math.sin(w0) / (2 * 1.41);
    const cw = Math.cos(w0);
    const a0 = 1 + alpha / A;
    return [(1 + alpha * A) / a0, (-2 * cw) / a0, (1 - alpha * A) / a0, (-2 * cw) / a0, (1 - alpha / A) / a0];
  });
  const pts: string[] = [];
  for (let x = 0; x <= W; x += 4) {
    const f = fmin * Math.pow(fmax / fmin, x / W);
    const w = (2 * Math.PI * f) / fs;
    let dbv = eq.enabled ? eq.preamp : 0;
    if (eq.enabled) {
      for (const c of coefs) {
        if (!c) continue;
        const [b0, b1, b2, a1, a2] = c;
        // |H(e^jw)|^2 for a biquad.
        const re = (k0: number, k1: number, k2: number) => k0 + k1 * Math.cos(w) + k2 * Math.cos(2 * w);
        const im = (k1: number, k2: number) => -(k1 * Math.sin(w) + k2 * Math.sin(2 * w));
        const num = re(b0, b1, b2) ** 2 + im(b1, b2) ** 2;
        const den = re(1, a1, a2) ** 2 + im(a1, a2) ** 2;
        dbv += 10 * Math.log10(num / den);
      }
    }
    const y = H / 2 - (Math.max(-range, Math.min(range, dbv)) / range) * (H / 2 - 4);
    pts.push(`${x},${y.toFixed(1)}`);
  }
  const gx = (f: number) => (Math.log(f / fmin) / Math.log(fmax / fmin)) * W;
  return (
    <svg className="eq-curve" viewBox={`0 0 ${W} ${H}`} preserveAspectRatio="none">
      {[100, 1000, 10000].map((f) => (
        <line key={f} x1={gx(f)} x2={gx(f)} y1={0} y2={H} className="grid" />
      ))}
      <line x1={0} x2={W} y1={H / 2} y2={H / 2} className="zero" />
      <polyline points={pts.join(" ")} className="resp" />
    </svg>
  );
}

function Cover({ path }: { path: string }) {
  const [ok, setOk] = useState(true);
  return ok ? <img src={coverUrl(path)} alt="" onError={() => setOk(false)} /> : <span>♪</span>;
}

function fmt(ms: number) {
  const s = Math.floor(ms / 1000);
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = String(s % 60).padStart(2, "0");
  return h ? `${h}:${String(m).padStart(2, "0")}:${sec}` : `${m}:${sec}`;
}

function Empty({ children }: { children: React.ReactNode }) {
  return <div className="empty">{children}</div>;
}
