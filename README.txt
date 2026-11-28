yt-dlp 下載助手（視窗版）
========================================

【第一次使用】
1. 解壓縮前：對 zip 按右鍵 → 內容 → 勾選「解除封鎖」→ 確定（避免 Windows 跳安全警告）
2. 把整個資料夾放到你想放的位置（例如 D:\工具\yt-dlp-helper）
3. 雙擊 Start.bat
4. 第一次會問要不要下載元件（yt-dlp、ffmpeg、deno，約 160 MB），按「是」等它跑完
   之後整個資料夾就是獨立的，不需要另外安裝，也不用設定 PATH

【平常使用】
貼上網址 → 選模式 → 開始下載
・可以一次貼多個網址（一行一個）
・網址帶播放清單時，會出現「下載整串播放清單」勾選框，不勾就只下載那一部
・「停止」會保留已下載的部分，下次同網址再按開始會續傳；直播錄影按停止會收尾存檔

【建議每一兩週按一次「安裝／更新元件」】
YouTube 常改版，yt-dlp 太舊是下載失敗和卡住最常見的原因。

【常見問題】
・出現「Sign in to confirm you're not a bot」：Cookies 選 firefox（Firefox 要已登入 YouTube）
・Chrome/Edge 的 cookies 在 Windows 上常常讀不到，建議用 Firefox
・視窗沒出現：改雙擊 Debug.bat，會顯示錯誤訊息
・設定（存放位置、模式等）會記在 app\settings.json

【資料夾內容】
Start.bat          啟動程式
Debug.bat          除錯用啟動（會留著黑色視窗）
app\               程式本體
bin\               yt-dlp / ffmpeg / deno（自動下載）
