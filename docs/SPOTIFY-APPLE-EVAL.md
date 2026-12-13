# Spotify / Apple Music 接入评估（2026-12-13）
- Spotify：Web API/App Remote 需开发者应用 + OAuth；2026 年起 Development Mode 应用所有者必须有 Premium、最多 5 名白名单用户、搜索上限 10；Extended Quota 仅组织（25 万 MAU 等）。播放控制 Premium only。$0 卡点：无 Premium 所有者账号则应用停摆。未接，不抓 Cookie、不绕 DRM。若用户有 Premium 并自建开发者应用，可按官方 OAuth 接搜索/歌单/播放控制（播放走 Spotify 设备）。
- Apple Music：MusicKit/Apple Music API 需付费 Apple Developer Program（$99/年）建 MusicKit key 签 developer token + 用户 Music User Token + Apple Music 订阅。$0 卡点：$99/年。未接。免费 iTunes Search API 只能目录搜索+30 秒试听，无账号歌单/完整播放，不冒充平台接入。
