// =====================================================================
// LGS & YKS Takip Sistemi — "telegram-webhook" Edge Function
// ---------------------------------------------------------------------
// 1) Telegram'dan gelen mesajlar (webhook):
//      /start <kod>  → veli / öğrenci / öğretmen bağlantısı (uygulamadaki düğmeden gelir)
//      /durum        → bugünkü soru durumu (veli/öğrenci) veya kısa özet (öğretmen)
//      /iptal        → bu sohbetteki tüm bildirimleri kapatır
//      /yardim       → komut listesi
//      "mat 40 fen 30" → (öğrenci sohbeti) bugünkü soru kaydına ekler
//      /duzelt mat 35  → o dersin bugünkü sayısını düzeltir; /kisaltmalar → ders kısaltmaları
//      /odev, /bitti 1, /geri 1, /kontrol 1 → ödev listesi ve işaretleme
//    İstek, Telegram'ın "X-Telegram-Bot-Api-Secret-Token" başlığıyla doğrulanır.
// 2) Uygulamadan Süper Admin isteği (Authorization: Bearer <oturum>):
//      { action: "setup" } → botu doğrular, kullanıcı adını kaydeder, webhook'u bu adrese kurar
// Bot anahtarı Supabase Vault'ta ("telegram_bot_token") durur.
// =====================================================================
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const todayTr = () => new Date(Date.now() + 3 * 3600 * 1000).toISOString().slice(0, 10);

async function tg(token: string, method: string, payload: Record<string, unknown>) {
  const res = await fetch(`https://api.telegram.org/bot${token}/${method}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  return await res.json().catch(() => ({ ok: false }));
}

async function rpcText(admin: SupabaseClient, fn: string, args: Record<string, unknown> = {}): Promise<string> {
  const { data, error } = await admin.rpc(fn, args);
  if (error) throw new Error(error.message);
  return String(data ?? "");
}

// ---------------------------------------------------------------------
// Telegram'dan soru kaydı: "mat 40 fen 30 par 25 kitap 20"
// ---------------------------------------------------------------------
const LGS_ALIASES: Record<string, string> = {
  mat: "Matematik", matematik: "Matematik",
  fen: "Fen Bilimleri", fenbilimleri: "Fen Bilimleri",
  tr: "Türkçe", turkce: "Türkçe",
  par: "Paragraf", paragraf: "Paragraf",
  ink: "İnkılap Tarihi", inkilap: "İnkılap Tarihi", tarih: "İnkılap Tarihi", inkilaptarihi: "İnkılap Tarihi",
  din: "Din Kültürü", dinkulturu: "Din Kültürü",
  ing: "İngilizce", ingilizce: "İngilizce",
};
const YKS_ALIASES: Record<string, string> = {
  tr: "TYT Türkçe", turkce: "TYT Türkçe", tyttr: "TYT Türkçe", tytturkce: "TYT Türkçe",
  par: "Paragraf", paragraf: "Paragraf",
  mat: "TYT Matematik", tytmat: "TYT Matematik", tytmatematik: "TYT Matematik", matematik: "TYT Matematik",
  fen: "TYT Fen", tytfen: "TYT Fen",
  sos: "TYT Sosyal", sosyal: "TYT Sosyal", tytsos: "TYT Sosyal", tytsosyal: "TYT Sosyal",
  aytmat: "AYT Matematik", aytmatematik: "AYT Matematik",
  fiz: "AYT Fizik", fizik: "AYT Fizik", aytfiz: "AYT Fizik", aytfizik: "AYT Fizik",
  kim: "AYT Kimya", kimya: "AYT Kimya", aytkim: "AYT Kimya", aytkimya: "AYT Kimya",
  biy: "AYT Biyoloji", biyo: "AYT Biyoloji", biyoloji: "AYT Biyoloji", aytbiy: "AYT Biyoloji",
  edb: "AYT Edebiyat-Sosyal", edebiyat: "AYT Edebiyat-Sosyal", aytsos: "AYT Edebiyat-Sosyal", aytedb: "AYT Edebiyat-Sosyal",
};
const ORTA_ALIASES: Record<string, string> = {
  mat: "Matematik", matematik: "Matematik",
  fen: "Fen Bilimleri", fenbilimleri: "Fen Bilimleri",
  tr: "Türkçe", turkce: "Türkçe",
  par: "Paragraf", paragraf: "Paragraf",
  sos: "Sosyal Bilgiler", sosyal: "Sosyal Bilgiler", sosyalbilgiler: "Sosyal Bilgiler",
  din: "Din Kültürü", dinkulturu: "Din Kültürü",
  ing: "İngilizce", ingilizce: "İngilizce",
};
const LISE_ALIASES: Record<string, string> = {
  mat: "Matematik", matematik: "Matematik",
  fiz: "Fizik", fizik: "Fizik",
  kim: "Kimya", kimya: "Kimya",
  biy: "Biyoloji", biyo: "Biyoloji", biyoloji: "Biyoloji",
  edb: "Türk Dili ve Edebiyatı", edebiyat: "Türk Dili ve Edebiyatı", tde: "Türk Dili ve Edebiyatı", tr: "Türk Dili ve Edebiyatı", turkce: "Türk Dili ve Edebiyatı",
  par: "Paragraf", paragraf: "Paragraf",
  tar: "Tarih", tarih: "Tarih",
  cog: "Coğrafya", cografya: "Coğrafya",
  fel: "Felsefe", felsefe: "Felsefe",
  ing: "İngilizce", ingilizce: "İngilizce",
  din: "Din Kültürü", dinkulturu: "Din Kültürü",
};
const ALIASES_BY_TRACK: Record<string, Record<string, string>> = { ORTA: ORTA_ALIASES, LGS: LGS_ALIASES, LISE: LISE_ALIASES, YKS: YKS_ALIASES };
function normTrack(t: unknown): string { return ["ORTA", "LGS", "LISE", "YKS"].includes(String(t)) ? String(t) : "LGS"; }
// deno-lint-ignore no-explicit-any
function goalFor(s: any, track: string): number {
  if (track === "YKS") return s?.yks_goal ?? 150;
  if (track === "LISE") return s?.lise_goal ?? 180;
  if (track === "ORTA") return s?.orta_goal ?? 100;
  return s?.lgs_goal ?? 80;
}
const BOOK_WORDS = new Set(["kitap", "sayfa", "okuma", "sf"]);

function normWord(w: string) {
  return w.toLocaleLowerCase("tr-TR")
    .replace(/ç/g, "c").replace(/ğ/g, "g").replace(/ı/g, "i").replace(/ö/g, "o").replace(/ş/g, "s").replace(/ü/g, "u")
    .replace(/[^a-z]/g, "");
}

type ParsedEntry = { subject: string; value: number };
function parseLogText(text: string, track: string): { entries: ParsedEntry[]; book: number; unknown: string[] } {
  const aliases = ALIASES_BY_TRACK[track] || LGS_ALIASES;
  const spaced = text.replace(/([^\d\s])(\d)/g, "$1 $2").replace(/(\d)([^\d\s])/g, "$1 $2");
  const tokens = spaced.split(/[\s,;:=+]+/).filter(Boolean);
  const entries: ParsedEntry[] = [];
  const unknown: string[] = [];
  let book = 0;
  let buf: string[] = [];
  for (const t of tokens) {
    if (/^\d{1,4}$/.test(t)) {
      const value = Number(t);
      const key = normWord(buf.join(""));
      const raw = buf.join(" ");
      buf = [];
      if (!key) continue;
      if (BOOK_WORDS.has(key)) { book += Math.min(value, 1000); continue; }
      const subject = aliases[key];
      if (!subject) { unknown.push(raw); continue; }
      if (value > 500) { unknown.push(`${raw} ${t} (çok büyük)`); continue; }
      entries.push({ subject, value });
    } else {
      buf.push(t);
    }
  }
  return { entries, book, unknown };
}

function aliasHelp(track: string) {
  if (track === "YKS") return "Kısaltmalar: tr, par, mat (TYT), fen (TYT), sos (TYT), aytmat, fiz, kim, biy, edb, kitap";
  if (track === "LISE") return "Kısaltmalar: mat, fiz, kim, biy, edb, par, tar, cog, fel, ing, din, kitap";
  if (track === "ORTA") return "Kısaltmalar: mat, fen, tr, par, sos, din, ing, kitap";
  return "Kısaltmalar: mat, fen, tr, par, ink, din, ing, kitap";
}

async function handleLogMessage(
  admin: SupabaseClient, reply: (t: string) => Promise<unknown>, username: string, text: string, mode: "add" | "set",
) {
  const { data: p } = await admin.from("profiles").select("full_name, branch, track").eq("username", username).maybeSingle();
  if (!p) return reply("Hesabın bulunamadı. Lütfen öğretmenine haber ver.");
  const track = normTrack(p.track);
  const { entries, book, unknown } = parseLogText(text, track);
  if (!entries.length && !book) {
    return reply(`🤔 Anlayamadım. Örnek: "mat 40 fen 30 par 25"\n${aliasHelp(track)}`);
  }
  const today = todayTr();
  const { data: row } = await admin.from("daily_logs").select("counts, book_title, book_pages")
    .eq("student_username", username).eq("log_date", today).maybeSingle();
  const counts: Record<string, number> = { ...(row?.counts ?? {}) };
  const changes: string[] = [];
  for (const e of entries) {
    const before = Number(counts[e.subject]) || 0;
    const after = mode === "set" ? e.value : before + e.value;
    counts[e.subject] = after;
    changes.push(mode === "set" ? `${e.subject}: ${before} → ${after}` : `${e.subject} +${e.value} (= ${after})`);
  }
  const bookPages = mode === "set" && book ? book : (Number(row?.book_pages) || 0) + book;
  if (book) changes.push(`📖 Kitap: ${bookPages} sayfa`);
  const { error } = await admin.from("daily_logs").upsert({
    student_username: username,
    student_name: p.full_name ?? username,
    branch: p.branch ?? "",
    log_date: today,
    book_title: row?.book_title ?? "",
    book_pages: bookPages,
    counts,
    updated_at: new Date().toISOString(),
  }, { onConflict: "student_username,log_date" });
  if (error) return reply("Kayıt yazılamadı, lütfen biraz sonra tekrar dene.");

  const { data: s } = await admin.from("telegram_settings").select("lgs_goal, yks_goal, orta_goal, lise_goal").eq("id", 1).maybeSingle();
  const goal = goalFor(s, track);
  const total = Object.values(counts).reduce((a, b) => a + (Number(b) || 0), 0);
  const status = total >= goal ? `🎉 Bugün ${total}/${goal} — hedef tamam, harikasın!` : `📈 Bugün ${total}/${goal} — hedefe ${goal - total} soru kaldı.`;
  const warn = unknown.length ? `\n\n⚠️ Anlaşılmayan: ${unknown.join(", ")}\n${aliasHelp(track)}` : "";
  return reply(`✅ Kaydedildi (${today})\n• ${changes.join("\n• ")}\n\n${status}${warn}`);
}


// ---------------------------------------------------------------------
// Telegram'dan ödev listesi ve işaretleme: /odev, /bitti 1 3, /geri 2, /kontrol 1 (veli)
// ---------------------------------------------------------------------
type HwItem = { id: string; subject: string; title: string; book: string; due: string; done: boolean; parent: boolean; teacher: string | null };
function addDays(d: string, n: number) { const x = new Date(d + "T00:00:00Z"); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); }
async function homeworkList(admin: SupabaseClient, username: string): Promise<{ name: string; items: HwItem[] } | null> {
  const { data: p } = await admin.from("profiles").select("full_name, branch, track").eq("username", username).maybeSingle();
  if (!p) return null;
  const today = todayTr();
  const { data: hws } = await admin.from("book_homeworks")
    .select("id, subject, title, branch, student_username, due_date, created_at, book_id")
    .eq("track", p.track ?? "LGS").gte("due_date", addDays(today, -7)).lte("due_date", addDays(today, 7))
    .order("due_date").order("created_at").order("id");
  const mine = (hws ?? []).filter((h: any) => (!h.branch || h.branch === p.branch) && (!h.student_username || h.student_username === username));
  const ids = mine.map((h: any) => h.id);
  const bookIds = Array.from(new Set(mine.map((h: any) => h.book_id).filter(Boolean)));
  const [{ data: st }, { data: books }] = await Promise.all([
    ids.length ? admin.from("homework_status").select("homework_id, done, parent_checked, teacher_status").eq("student_username", username).in("homework_id", ids) : Promise.resolve({ data: [] as any[] }),
    bookIds.length ? admin.from("books").select("id, title").in("id", bookIds) : Promise.resolve({ data: [] as any[] }),
  ]);
  const items: HwItem[] = mine.map((h: any) => {
    const s = (st ?? []).find((x: any) => x.homework_id === h.id);
    return { id: h.id, subject: h.subject, title: h.title, book: (books ?? []).find((b: any) => b.id === h.book_id)?.title ?? "", due: h.due_date, done: Boolean(s?.done), parent: Boolean(s?.parent_checked), teacher: s?.teacher_status ?? null };
  }).filter((x: HwItem) => !(x.due < today && x.done && x.teacher));   // kontrol edilmiş eski ödevleri gizle
  return { name: p.full_name ?? username, items };
}
function dueLabel(due: string) {
  const t = todayTr();
  if (due < t) return "⚠️ süresi geçti";
  if (due === t) return "son gün BUGÜN";
  if (due === addDays(t, 1)) return "son gün yarın";
  return "son gün " + due.slice(8, 10) + "." + due.slice(5, 7);
}
function homeworkText(name: string, items: HwItem[], role: string) {
  if (!items.length) return `📋 ${name}: önümüzdeki 7 gün için ödev görünmüyor 👏`;
  const lines = items.map((x, i) => `${i + 1}. ${x.done ? "✅" : "⬜"}${role === "parent" && x.parent ? "👪" : ""} ${x.subject} • ${x.book ? x.book + " • " : ""}${x.title} — ${dueLabel(x.due)}${x.teacher === "complete" ? " (öğretmen ✔)" : x.teacher === "missing" ? " (öğretmen: yapılmamış)" : x.teacher === "partial" ? " (öğretmen: eksik)" : ""}`);
  const open = items.filter(x => !x.done).length;
  const tip = role === "student"
    ? "\n\nBitirdiğini işaretle: /bitti 1  (birden çok: /bitti 1 3)\nYanlış işaretlediysen: /geri 1\nFotoğraf eklemek için uygulamadaki Ödev sekmesini kullan."
    : "\n\nÖğrenci \"bitti\" dediği ödevi kontrol ettiyseniz: /kontrol 1  (birden çok: /kontrol 1 3)";
  return `📋 ${name} — ödevler (${open} açık):\n${lines.join("\n")}${tip}`;
}
async function handleHomeworkCmd(admin: SupabaseClient, reply: (t: string) => Promise<unknown>, links: any[], cmd: string, rest: string) {
  const stuLink = links.find((l: any) => l.role === "student");
  const parLink = links.find((l: any) => l.role === "parent");
  const link = cmd === "/kontrol" ? (parLink ?? null) : (cmd === "/odev" ? (stuLink ?? parLink) : stuLink);
  if (!link) {
    if (cmd === "/kontrol") return reply("Bu komut veli olarak bağlanan sohbetten kullanılır.");
    if (cmd === "/odev") return reply("Bu sohbet henüz bir öğrenci ya da veli hesabına bağlı değil.\n\n" + HELP);
    return reply("Ödev işaretleme yalnızca öğrencinin kendi bağladığı sohbetten yapılır.");
  }
  const data = await homeworkList(admin, link.username);
  if (!data) return reply("Hesap bulunamadı. Lütfen öğretmene haber verin.");
  if (cmd === "/odev") return reply(homeworkText(data.name, data.items, link.role));
  const nums = Array.from(new Set((rest.match(/\d+/g) ?? []).map(Number))).filter(n => n >= 1 && n <= data.items.length);
  if (!nums.length) return reply(data.items.length ? `Hangi ödev? Önce /odev yazıp numarasına bakın. Örnek: ${cmd} 1` : "Listede ödev yok 👏");
  const changed: string[] = [];
  for (const n of nums) {
    const x = data.items[n - 1];
    const row: Record<string, unknown> = { homework_id: x.id, student_username: link.username };
    if (cmd === "/bitti") { row.done = true; row.done_at = new Date().toISOString(); }
    else if (cmd === "/geri") {
      if (x.teacher) { changed.push(`${n}. ${x.subject} — öğretmen kontrol ettiği için geri alınamaz`); continue; }
      row.done = false; row.done_at = null;
    } else { if (!x.done) { changed.push(`${n}. ${x.subject} — öğrenci henüz "bitti" demedi`); continue; } row.parent_checked = true; row.parent_checked_at = new Date().toISOString(); }
    const { error } = await admin.from("homework_status").upsert(row, { onConflict: "homework_id,student_username" });
    changed.push(error ? `${n}. ${x.subject} — kaydedilemedi` : `${n}. ${x.subject} • ${x.title} ${cmd === "/bitti" ? "✅" : cmd === "/geri" ? "↩️ geri alındı" : "👪 kontrol edildi"}`);
  }
  const after = await homeworkList(admin, link.username);
  const open = after ? after.items.filter(x => !x.done).length : 0;
  return reply(`${changed.join("\n")}\n\n${open ? `Açık ödev: ${open}` : "🎉 Tüm ödevler tamam!"} • Liste için /odev`);
}

const HELP = [
  "📚 Öğrenci Takip Sistemi bildirim botu (5–12. sınıf)",
  "",
  "✍️ Öğrenciler: bugünkü sorularını yazarak kaydet → mat 40 fen 30 par 25 kitap 20",
  "/duzelt mat 35 — bir dersin bugünkü sayısını düzelt",
  "/odev — ödev listesi • /bitti 1 — ödevi tamamlandı işaretle • /geri 1 — geri al",
  "/kontrol 1 — (veli) öğrencinin bitirdiği ödevi kontrol ettim",
  "/kisaltmalar — ders kısaltmaları",
  "/durum — bugünkü soru durumu",
  "/iptal — bu sohbetteki bildirimleri kapat",
  "/yardim — bu liste",
  "",
  "Bağlanmak için uygulamadaki \"Telegram'a bağlan\" düğmesini kullanın.",
].join("\n");

async function handleUpdate(admin: SupabaseClient, token: string, update: Record<string, any>) {
  const msg = update.message ?? update.edited_message;
  if (!msg?.chat?.id || typeof msg.text !== "string") return;
  const chatId: number = msg.chat.id;
  const text = msg.text.trim();
  const [cmdRaw, arg] = text.split(/\s+/, 2);
  const restText = text.slice(cmdRaw.length).trim();
  const cmd = cmdRaw.split("@")[0].toLowerCase();
  const reply = (t: string) => tg(token, "sendMessage", { chat_id: chatId, text: t, disable_web_page_preview: true });

  if (cmd === "/start") {
    if (!arg) return reply(HELP);
    const { data: code } = await admin.from("telegram_link_codes").select("*").eq("code", arg).maybeSingle();
    const expired = !code || code.used_at || (Date.now() - new Date(code.created_at).getTime()) > 24 * 3600 * 1000;
    if (expired) {
      return reply("⚠️ Bu bağlantının süresi dolmuş ya da daha önce kullanılmış. Lütfen uygulamadaki \"Telegram'a bağlan\" düğmesine yeniden basın.");
    }
    const chatName = [msg.chat.first_name, msg.chat.last_name].filter(Boolean).join(" ") || msg.chat.title || "";
    const { error } = await admin.from("telegram_links").upsert(
      { chat_id: chatId, username: code.username, role: code.role, chat_name: chatName, active: true, linked_at: new Date().toISOString() },
      { onConflict: "chat_id,username,role" },
    );
    if (error) return reply("Bağlantı kaydedilemedi, lütfen daha sonra tekrar deneyin.");
    await admin.from("telegram_link_codes").update({ used_at: new Date().toISOString() }).eq("code", arg);

    const { data: prof } = await admin.from("profiles").select("full_name").eq("username", code.username).maybeSingle();
    const name = prof?.full_name || code.username;
    const { data: s } = await admin.from("telegram_settings").select("send_hour").eq("id", 1).maybeSingle();
    const hour = String(s?.send_hour ?? 21).padStart(2, "0");
    if (code.role === "parent") {
      return reply(`✅ Bağlantı tamam.\n\n${name} bir gün soru kaydı girmezse ya da günlük hedefin yarısının altında kalırsa her akşam ${hour}:00'te size bilgi verilecek.\n\nDurumu istediğiniz an görmek için /durum, ödevler için /odev yazın. Bildirimleri kapatmak için /iptal.`);
    }
    if (code.role === "student") {
      return reply(`✅ Merhaba ${name.split(" ")[0]}! Kaydını girmeyi unuttuğun günlerde ${hour}:00'te sana hatırlatma gelecek.\n\n✍️ Sorularını buraya yazarak da kaydedebilirsin: mat 40 fen 30 par 25\n/duzelt mat 35 — düzeltme\n/odev — ödevlerin, /bitti 1 — ödevi bitirdim\n/durum — bugünkü durumun\n/iptal — hatırlatmaları kapat`);
    }
    return reply(`✅ Merhaba ${name}! Her akşam ${hour}:00'te öğrenci özeti bu sohbete gelecek.\n\n/durum — anlık özet\n/iptal — özetleri kapat`);
  }

  const { data: links } = await admin.from("telegram_links").select("*").eq("chat_id", chatId).eq("active", true);

  if (cmd === "/iptal" || cmd === "/stop") {
    await admin.from("telegram_links").update({ active: false }).eq("chat_id", chatId);
    return reply("🔕 Bu sohbetteki bildirimler kapatıldı. Yeniden açmak için uygulamadaki \"Telegram'a bağlan\" düğmesini kullanabilirsiniz.");
  }

  const studentLink = links?.find((l: any) => l.role === "student");

  if (cmd === "/kisaltmalar") {
    if (!studentLink) return reply(aliasHelp("LGS") + "\n(YKS) " + aliasHelp("YKS"));
    const { data: p } = await admin.from("profiles").select("track").eq("username", studentLink.username).maybeSingle();
    return reply(aliasHelp(normTrack(p?.track)));
  }

  if (["/odev", "/odevler", "/bitti", "/geri", "/kontrol"].includes(cmd)) {
    return handleHomeworkCmd(admin, reply, links ?? [], cmd === "/odevler" ? "/odev" : cmd, restText);
  }

  if (cmd === "/duzelt") {
    if (!studentLink) return reply("Soru kaydı yalnızca öğrenci olarak bağlanan sohbetten girilebilir.");
    if (!restText) return reply("Örnek: /duzelt mat 35");
    return handleLogMessage(admin, reply, studentLink.username, restText, "set");
  }

  if (!cmd.startsWith("/") && /\d/.test(text)) {
    if (!studentLink) {
      return reply("Soru kaydı yalnızca öğrencinin kendi bağladığı sohbetten girilebilir.\n\n" + HELP);
    }
    return handleLogMessage(admin, reply, studentLink.username, text, "add");
  }

  if (cmd === "/durum") {
    if (!links?.length) return reply("Bu sohbet henüz bir hesaba bağlı değil.\n\n" + HELP);
    const { data: s } = await admin.from("telegram_settings").select("*").eq("id", 1).maybeSingle();
    const lines: string[] = [];
    for (const l of links) {
      if (l.role === "teacher") {
        const { data: students } = await admin.from("profiles").select("username, full_name, track").eq("role", "student");
        let missing = 0, met = 0;
        for (const st of students ?? []) {
          const total = Number(await rpcText(admin, "student_total_today", { p_username: st.username })) || 0;
          const goal = goalFor(s, normTrack(st.track));
          if (total === 0) missing++;
          if (total >= goal) met++;
        }
        lines.push(`📊 Bugün (${todayTr()}): ${students?.length ?? 0} öğrenci • ✅ hedefi tutturan ${met} • ⏱️ kayıt girmeyen ${missing}`);
      } else {
        const { data: p } = await admin.from("profiles").select("full_name, track").eq("username", l.username).maybeSingle();
        const total = Number(await rpcText(admin, "student_total_today", { p_username: l.username })) || 0;
        const goal = goalFor(s, normTrack(p?.track));
        const pct = Math.round((total / goal) * 100);
        const icon = total >= goal ? "✅" : (total === 0 ? "⏱️" : "📈");
        lines.push(`${icon} ${p?.full_name ?? l.username}: bugün ${total} / ${goal} soru (%${pct})`);
      }
    }
    return reply(lines.join("\n"));
  }

  return reply(HELP);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Yalnızca POST desteklenir." }, 405);

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  let token = "";
  let secret = "";
  try {
    token = await rpcText(admin, "telegram_token");
    secret = await rpcText(admin, "telegram_webhook_secret");
  } catch (_) {
    return json({ error: "Sunucu yapılandırması okunamadı." }, 500);
  }

  // --- 1) Telegram webhook -------------------------------------------
  const tgSecret = req.headers.get("X-Telegram-Bot-Api-Secret-Token");
  if (tgSecret !== null) {
    if (!secret || tgSecret !== secret || !token) return new Response("forbidden", { status: 403 });
    try {
      await handleUpdate(admin, token, await req.json());
    } catch (e) {
      console.error("telegram update error", e);
    }
    return new Response("ok"); // Telegram'a her zaman 200 dön (tekrar denemesin)
  }

  // --- 2) Uygulamadan Süper Admin isteği -------------------------------
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: userData } = await admin.auth.getUser(jwt);
  if (!userData?.user) return json({ error: "Oturum geçersiz." }, 401);
  const { data: me } = await admin.from("profiles").select("role, is_super_admin").eq("auth_id", userData.user.id).maybeSingle();
  if (!me || me.role !== "teacher" || !me.is_super_admin) return json({ error: "Bu işlem yalnızca Süper Admin içindir." }, 403);

  const body = await req.json().catch(() => ({}));
  if (body.action === "setup") {
    if (!token) {
      return json({ error: "Bot anahtarı bulunamadı. Supabase › Vault'a \"telegram_bot_token\" adıyla ekleyin." }, 400);
    }
    const meRes = await tg(token, "getMe", {});
    if (!meRes.ok) return json({ error: "Bot anahtarı geçersiz görünüyor (Telegram reddetti)." }, 400);
    const botUsername = meRes.result.username as string;
    await admin.from("telegram_settings").update({ bot_username: botUsername }).eq("id", 1);

    const url = `${Deno.env.get("SUPABASE_URL")}/functions/v1/telegram-webhook`;
    const hook = await tg(token, "setWebhook", { url, secret_token: secret, allowed_updates: ["message"], drop_pending_updates: true });
    if (!hook.ok) return json({ error: "Webhook kurulamadı: " + (hook.description ?? "bilinmeyen hata") }, 400);
    await tg(token, "setMyCommands", {
      commands: [
        { command: "odev", description: "Ödev listesi" },
        { command: "bitti", description: "Ödevi bitti işaretle (ör. /bitti 1)" },
        { command: "durum", description: "Bugünkü soru durumu" },
        { command: "duzelt", description: "Bir dersin bugünkü sayısını düzelt (ör. /duzelt mat 35)" },
        { command: "kontrol", description: "Veli: ödevi kontrol ettim (ör. /kontrol 1)" },
        { command: "kisaltmalar", description: "Ders kısaltmaları" },
        { command: "iptal", description: "Bildirimleri kapat" },
        { command: "yardim", description: "Komut listesi" },
      ],
    });
    return json({ ok: true, bot_username: botUsername });
  }

  return json({ error: "Bilinmeyen işlem." }, 400);
});
