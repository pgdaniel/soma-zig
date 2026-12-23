// Thin client for soma's HTTP API (zig/src/web.zig).

export type Status = {
  playing: boolean;
  connecting: boolean;
  channel: string;
  channel_id: string;
  track: string;
  volume: number;
  paused: boolean;
  source: "" | "radio" | "file";
  file: string;
  title: string;
  artist: string;
  album: string;
  position_ms: number;
  duration_ms: number;
  queue_pos: number;
  queue_len: number;
  message: string;
};

export type Channel = {
  id: string;
  title: string;
  description: string;
  genre: string;
  dj: string;
  listeners: string;
  last_playing: string;
  image: string;
};

export type Track = { path: string; title: string; artist: string; album: string; track: number };
export type Library = { root: string; files: Track[]; scanning: boolean };

export const coverUrl = (path: string) => `/api/cover?file=${encodeURIComponent(path)}`;

async function getJson<T>(path: string): Promise<T> {
  const res = await fetch(path, { cache: "no-store" });
  if (!res.ok) throw new Error(`${path}: ${res.status}`);
  return res.json() as Promise<T>;
}

export const getStatus = () => getJson<Status>("/api/status");
export const getChannels = () => getJson<Channel[]>("/api/channels");
export const getLibrary = () => getJson<Library>("/api/library");

/** Send one command line (same syntax as the Unix socket). */
export async function cmd(line: string): Promise<void> {
  const res = await fetch("/api/cmd", { method: "POST", body: line });
  if (!res.ok) throw new Error((await res.text()).trim());
}

/** Equalizer for the output device soma last opened (zig/src/eq.zig). */
export type Eq = {
  device: string;
  enabled: boolean;
  preamp: number;
  max_db: number;
  freqs: number[];
  gains: number[];
  devices: string[];
};

export const getEq = () => getJson<Eq>("/api/eq");

/** Edit the EQ: `band <i> <dB>`, `bands <dB x10>`, `preamp <dB>`, `on`, `off`, `reset`. */
export async function eqCmd(line: string): Promise<Eq> {
  const res = await fetch("/api/eq", { method: "POST", body: line });
  if (!res.ok) throw new Error((await res.text()).trim());
  return res.json() as Promise<Eq>;
}
