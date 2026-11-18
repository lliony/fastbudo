---
name: sync-site
description: FastBudo 官网（site/）更新完成后，先询问大王是否同步部署到阿里云 ECS，确认后 rsync 上传并验证。网站文件更新完成、准备收尾时使用。
---

# 官网同步到 ECS

## 流程

1. 网站文件（site/）更新完成、准备收尾时，先向大王询问是否同步到服务器（默认给出「同步」「暂不同步」两个选项）；未经确认不上传。
2. 确认同步后执行（`--chmod` 必带：rsync 会保留本地 600 权限，nginx worker 读不了会 403）：

   ```bash
   rsync -av --delete --chmod=Du=rwx,Dgo=rx,Fu=rw,Fgo=r site/ root@47.118.53.188:/var/www/fastbudo/
   ```

3. 外网验证，两处均应返回 200：

   ```bash
   curl --noproxy '*' -s -o /dev/null -w '%{http_code}\n' -H "Host: forbettter.site" http://47.118.53.188/
   curl --noproxy '*' -s -o /dev/null -w '%{http_code}\n' http://47.118.53.188:8080/
   ```

   非 200 时按部署笔记排查（OpenViking `viking://user/default/resources/fastbudo/notes/2026-11-18-官网部署ECS.md`：403 多为权限，首页错站多为 default_server 被抢）。
4. 把同步结果写进收尾汇报；选择暂不同步时，明确说明「本地已更新、未上服务器」。

## 说明

- 静态文件即时生效，无需 reload nginx。
- 服务器布局：`forbettter.site`/`www` 与 `:8080` → `/var/www/fastbudo`；IP 直访 80 → PicStudio；`pic.forbettter.site` → `/var/www/picstudio`（不属于本 Skill 范围）。
