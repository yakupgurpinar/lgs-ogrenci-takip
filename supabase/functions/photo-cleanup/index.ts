// =====================================================================
// LGS & YKS Takip Sistemi — "photo-cleanup" Edge Function
// ---------------------------------------------------------------------
// Son günü (ya da son gün yoksa veriliş tarihi) 60 günden eski ödevlerin
// fotoğraflarını depodan siler ve kayıttaki bağlantıyı boşaltır.
//
// Her gece pg_cron tarafından çağrılır (03:20 TSİ). Parametre almaz ve yalnızca
// saklama süresi dolmuş fotoğrafları siler; bu yüzden kimin çağırdığı önemli
// değildir (erken çağrılması da yalnızca zaten süresi dolmuş veriyi siler).
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";

const RETENTION_DAYS = 60;
const BUCKET = "homework-photos";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const cutoffDate = new Date(Date.now() - RETENTION_DAYS * 864e5);
  const cutoff = cutoffDate.toISOString().slice(0, 10);
  try {
    const { data: hws, error } = await sb.from("book_homeworks").select("id")
      .or(`due_date.lt.${cutoff},and(due_date.is.null,created_at.lt.${cutoffDate.toISOString()})`)
      .limit(10000);
    if (error) throw new Error(error.message);
    const ids = (hws ?? []).map((h) => h.id as string);
    let removed = 0, cleared = 0;
    for (let i = 0; i < ids.length; i += 200) {
      const chunk = ids.slice(i, i + 200);
      const { data: rows, error: e2 } = await sb.from("homework_status")
        .select("homework_id, student_username, photo_path").in("homework_id", chunk).not("photo_path", "is", null);
      if (e2) throw new Error(e2.message);
      const paths = (rows ?? []).map((r) => String(r.photo_path)).filter((p) => p && !p.startsWith("data:"));
      for (let j = 0; j < paths.length; j += 100) {
        const { data: del, error: e3 } = await sb.storage.from(BUCKET).remove(paths.slice(j, j + 100));
        if (e3) throw new Error(e3.message);
        removed += del?.length ?? 0;
      }
      if ((rows ?? []).length) {
        const { error: e4, count } = await sb.from("homework_status").update({ photo_path: null }, { count: "exact" })
          .in("homework_id", chunk).not("photo_path", "is", null);
        if (e4) throw new Error(e4.message);
        cleared += count ?? 0;
      }
    }
    return json({ ok: true, cutoff, retention_days: RETENTION_DAYS, removed_files: removed, cleared_rows: cleared });
  } catch (e) {
    return json({ ok: false, error: (e as Error).message }, 500);
  }
});
