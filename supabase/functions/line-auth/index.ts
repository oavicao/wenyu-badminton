// 文羽羽球館：LINE 綁定／LINE 登入
// 前台用 LIFF 取得 LINE 的 ID Token 傳過來，這裡向 LINE 驗證後：
//   mode = 'bind'  → 綁到目前登入的會員
//   mode = 'login' → 找到綁定這個 LINE 的會員並登入；沒有就用 LINE 建一個新會員
// 需要的 Secrets：LINE_LOGIN_CHANNEL_ID（LINE Login 頻道的 Channel ID）
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  try {
    const body = await req.json();
    const { id_token, mode } = body;
    // 前台的診斷紀錄（LINE 流程走到哪一步），只寫進 log，不碰資料庫
    if (mode === 'log') { console.log('[client]', JSON.stringify(body.info || {}).slice(0, 1000)); return json({ ok: true }); }
    const channelId = Deno.env.get('LINE_LOGIN_CHANNEL_ID');
    if (!channelId) return json({ error: 'LINE_NOT_SETUP' }, 500);
    if (!id_token) return json({ error: 'NO_TOKEN' }, 400);

    // 1. 請 LINE 驗證 ID Token（確認是發給我們這個頻道、沒過期）
    const v = await fetch('https://api.line.me/oauth2/v2.1/verify', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ id_token, client_id: channelId })
    });
    const line = await v.json();
    if (!v.ok || !line.sub) return json({ error: 'LINE_TOKEN_INVALID', detail: line.error_description || '' }, 401);
    const sub: string = line.sub, name = String(line.name || '').slice(0, 40), picture = line.picture || null;

    const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
      auth: { persistSession: false, autoRefreshToken: false }
    });
    const lineCols = { line_user_id: sub, line_name: name, line_picture: picture, line_linked_at: new Date().toISOString() };
    const { data: owner, error: oe } = await admin.from('profiles').select('id').eq('line_user_id', sub).maybeSingle();
    if (oe) throw oe;  // 讀不到會員資料（例如權限不足）就直接回報，不要誤當成新會員

    // 2a. 綁定到目前登入的會員
    if (mode === 'bind') {
      const jwt = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
      const { data: u, error } = await admin.auth.getUser(jwt);
      if (error || !u?.user) return json({ error: 'NOT_LOGGED_IN' }, 401);
      if (owner && owner.id !== u.user.id) return json({ error: 'LINE_TAKEN' }, 409);
      const { error: e2 } = await admin.from('profiles').update(lineCols).eq('id', u.user.id);
      if (e2) throw e2;
      return json({ ok: true, line_name: name });
    }

    // 2b. LINE 登入
    let uid = owner?.id as string | undefined, isNew = false, email = '';
    if (uid) {
      const { data: au, error } = await admin.auth.admin.getUserById(uid);
      if (error || !au?.user?.email) return json({ error: 'NO_EMAIL' }, 400);
      email = au.user.email;
      await admin.from('profiles').update({ line_name: name, line_picture: picture }).eq('id', uid);
    } else {
      // 沒綁過：用 LINE 建立新會員（系統用的 Email，不會寄信）
      email = 'line_' + sub.toLowerCase() + '@line.we-nyu.com';
      const { data: c, error: ce } = await admin.auth.admin.createUser({ email, email_confirm: true, user_metadata: { name, line: true } });
      if (ce && !/already|registered|exists/i.test(ce.message)) throw ce;
      uid = c?.user?.id;
      if (!uid) {
        const { data: p } = await admin.from('profiles').select('id').eq('email', email).maybeSingle();
        uid = p?.id;
      }
      if (!uid) return json({ error: 'CREATE_FAILED' }, 500);
      const { error: e3 } = await admin.from('profiles').update(lineCols).eq('id', uid);
      if (e3) throw e3;
      isNew = true;
    }
    // 3. 產生一次性登入碼，前台用 verifyOtp 換成登入狀態
    const { data: l, error: le } = await admin.auth.admin.generateLink({ type: 'magiclink', email });
    if (le) throw le;
    return json({ token_hash: l.properties.hashed_token, is_new: isNew });
  } catch (e) {
    console.error('line-auth failed:', (e as Error)?.message || e);
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
