// Edge Function: boleto-pdf
// Busca o PDF da 2ª via de um boleto da Hinova (link curto "short.hinova.com.br")
// e devolve para o painel. O navegador não consegue baixar direto (a Hinova não
// libera CORS); daqui do servidor não existe essa trava.
// Segurança: só usuários logados no Nexa (verify_jwt + getUser) e só links da Hinova.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Expose-Headers": "x-boleto-status",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const HOST_OK = (h: string) => h === "hinova.com.br" || h.endsWith(".hinova.com.br");
const MAX_BYTES = 8 * 1024 * 1024;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ erro: "Método não permitido" }, 405);

  // só usuário logado (o token anônimo do site não serve)
  const auth = req.headers.get("Authorization") || "";
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: auth } },
  });
  const { data: u } = await sb.auth.getUser();
  if (!u?.user) return json({ erro: "Faça login no Nexa para baixar boletos" }, 401);

  let body: { url?: string };
  try { body = await req.json(); } catch { return json({ erro: "JSON inválido" }, 400); }
  let url: URL;
  try { url = new URL(String(body.url || "")); } catch { return json({ erro: "Link inválido" }, 400); }
  if (url.protocol !== "https:" || !HOST_OK(url.hostname)) return json({ erro: "Só links de boleto da Hinova" }, 400);

  // segue até 5 redirecionamentos, sempre em https
  let res: Response | null = null;
  for (let i = 0; i < 6; i++) {
    res = await fetch(url, { redirect: "manual", headers: { "User-Agent": "Mozilla/5.0 (Nexa Gestao)" } });
    const loc = res.headers.get("location");
    if (res.status >= 300 && res.status < 400 && loc) {
      const next = new URL(loc, url);
      if (next.protocol !== "https:") return json({ erro: "Redirecionamento inseguro" }, 502);
      url = next; continue;
    }
    break;
  }
  if (!res || !res.ok) return json({ erro: `A Hinova respondeu ${res ? res.status : "sem resposta"}` }, 502);

  const buf = new Uint8Array(await res.arrayBuffer());
  if (buf.byteLength > MAX_BYTES) return json({ erro: "Arquivo grande demais" }, 413);
  const isPdf = buf.byteLength > 4 && buf[0] === 0x25 && buf[1] === 0x50 && buf[2] === 0x44 && buf[3] === 0x46; // %PDF
  if (!isPdf) {
    const txt = new TextDecoder().decode(buf.slice(0, 600));
    const expirado = /prazo|expir/i.test(txt);
    return json({ erro: expirado ? "O prazo para emissão deste boleto expirou" : "A Hinova não devolveu um PDF", status: expirado ? "expirado" : "nao_pdf" }, 422);
  }
  return new Response(buf, { headers: { ...CORS, "Content-Type": "application/pdf", "x-boleto-status": "ok" } });
});
