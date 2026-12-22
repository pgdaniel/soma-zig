import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { cmd, coverUrl, getChannels, getLibrary, getStatus, type Channel, type Library, type Status, type Track } from "./api";

type Tab = "radio" | "library";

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
        </nav>
        <div className={`conn ${online ? "ok" : "bad"}`} title={online ? "Connected" : "Can't reach soma"} />
      </header>

      <main className="content">
        {tab === "radio" ? (
          <RadioView channels={channels} status={status} send={send} />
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
