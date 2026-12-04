// 文羽羽球館：把會員通知推播到 LINE
// 資料庫有新通知時（預約成功、館方取消、會員開通、快到期…）會自動呼叫這裡，只推給有綁 LINE 的會員。
// 需要的 Secrets：LINE_CHANNEL_ACCESS_TOKEN（Messaging API 的 Channel access token）
//               LINE_LIFF_ID（選填：通知裡的連結會在 LINE 裡直接開網站並自動登入）
import { createClient } from 'npm:@supabase/supabase-js@2';

const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  try {
    const { id } = await req.json();
    const token = Deno.env.get('LINE_CHANNEL_ACCESS_TOKEN');
    if (!token) return json({ skip: 'NO_TOKEN' });
    if (!id) return json({ error: 'NO_ID' }, 400);
    const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
      auth: { persistSession: false, autoRefreshToken: false }
    });
    // 先標記「已推播」，同一則通知只會推一次
    const { data: n } = await admin.from('notifications').update({ line_sent_at: new Date().toISOString() })
      .eq('id', id).is('line_sent_at', null).select('id,user_id,title,body').maybeSingle();
    if (!n) return json({ skip: 'ALREADY_SENT' });
    const { data: p } = await admin.from('profiles').select('line_user_id').eq('id', n.user_id).maybeSingle();
    if (!p?.line_user_id) return json({ skip: 'NOT_LINKED' });

    const liff = Deno.env.get('LINE_LIFF_ID');
    const link = liff ? 'https://liff.line.me/' + liff + '/#mine' : 'https://we-nyu.com/#mine';
    const text = ('【文羽羽球館】' + n.title + '\n' + (n.body || '') + '\n\n查看我的預約：' + link).slice(0, 4900);
    const r = await fetch('https://api.line.me/v2/bot/message/push', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + token },
      body: JSON.stringify({ to: p.line_user_id, messages: [{ type: 'text', text }] })
    });
    if (!r.ok) {
      const detail = await r.text();
      console.error('LINE push rejected:', r.status, detail);
      await admin.from('notifications').update({ line_sent_at: null }).eq('id', id);
      return json({ error: 'LINE_PUSH_FAILED', detail }, 502);
    }
    return json({ ok: true });
  } catch (e) {
    console.error('line-push failed:', (e as Error)?.message || e);
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
