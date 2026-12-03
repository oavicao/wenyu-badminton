// 文羽羽球館：Supabase 連線設定
// 到 Supabase 專案 → Project Settings → API，複製「Project URL」和「anon public」key 貼在下面。
// 兩個都留空的話，網站會以「示範模式」運作（資料只存在各自的裝置）。
// anon key 本來就是公開用的金鑰，可以放在網站上；千萬不要貼 service_role key。
window.WENYU_CONFIG = {
  url: 'https://tgaowzsonfauoswyhcrc.supabase.co',
  anonKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InRnYW93enNvbmZhdW9zd3loY3JjIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTYyMDkwMTUsImV4cCI6MjExMTc4NTAxNX0.ChpdCiu0WFw3AIu92pe9pb-efxsjzfgHnjB_iRlwFWI',
  // 要顯示的第三方登入按鈕：在 Supabase 開好哪個就填哪個，例如 ['google'] 或 ['google', 'apple']
  providers: ['google'],
  // LINE 登入／綁定：LINE Developers → LINE Login 頻道 → LIFF 的 LIFF ID（例如 2001234567-AbCdEfGh）。留空＝不顯示 LINE 功能
  lineLiffId: '2012970827-9zK96mbx'
};
