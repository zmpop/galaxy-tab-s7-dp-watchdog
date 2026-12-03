# 版本台账 · v1.4.0 旁支

## 发布原则

**已发布的版本不被改写。** 任何代码变更都必须新增一组「目录 + tag + Release 附件」，而不是覆盖
现有任何一个。理由很实际：2026-12-03 曾把同一个 `v1.4.0+fs1` 连续改了三遍并两次删除重建 Release
附件，结果原版二进制再也找不回来，装机的模块和不装机的用户说的是两件事。

所以现在的约定是：

| 动作 | 做法 |
|---|---|
| 改代码 | 新建目录 `v1.4.0-fsN/`，不动旧目录 |
| 发布 | 打新 tag `v1.4.0-fsN`，建新 Release，传新附件 |
| 修文档 | 可以改，但版本归属必须写清楚（见本文） |
| 回滚 | `git checkout v1.4.0-fsN -- <目录>` 或直接下对应 Release 附件 |

## 版本对照

| 版本 | 目录 | tag | 附件 | 字节 | sha256（前 16 位） |
|---|---|---|---|---|---|
| v1.4.0+fs1 | `v1.4.0-force-sink/` | `v1.4.0-fs1` | `tab_dp_watchdog-v1.4.0-fs1.zip` | 48563 | `71f66d372a2bfb0f` |
| v1.4.0+fs2 | `v1.4.0-fs2/` | `v1.4.0-fs2` | `tab_dp_watchdog-v1.4.0-fs2.zip` | 48862 | `7b14c2d46de8b2f8` |
| v1.4.0+fs3 | `v1.4.0-fs3/` | `v1.4.0-fs3` | `tab_dp_watchdog-v1.4.0-fs3.zip` | 49212 | `81b0ec058f52a048` |

三个版本的共同点：都是 **v1.4.0 原始骨架 + Web「供电方向」开关**，没有 1.11.x 的 `otgcut`、
hold 锁存和软恢复阶梯。区别只在唤醒恢复速度与路径。

## 逐版差异

### v1.4.0+fs1 —— 原始版本（基线）

v1.4.0 上加「供电方向」开关：6 处代码 + 4 处前端，详见
[docs/FORCE_SINK-v1.4.0-改造说明.md](docs/FORCE_SINK-v1.4.0-改造说明.md) 与
[patches/v1.4.0-add-force-sink.patch](patches/v1.4.0-add-force-sink.patch)。

唤醒行为：`FORCE_SINK=1` 时主循环直接跳过 `restore_video()`，只能等 `service.sh` 的 DP 看门狗
数满 2 个 strike 再走 `port_type` 虚拟拔插。实测息屏再点亮约 **8 秒**。

### v1.4.0+fs2 —— 唤醒 8s → 1.88s（`usb/online=1` 工况）

1. 删掉 `FORCE_SINK=1` 时对 `restore_video()` 的屏蔽。开关只管供电方向，不该连带关掉恢复路径
   ——`restore_video()` 自带 `RESTORE_REQUIRE_VBUS` 校验，屏没电时自己就会返回 2、不写 `hpd`。
2. `restore_video()` 里写 `hpd=1` 前先确保节点为 0，否则 hpd 本来就高时是空操作，内核看不到
   边沿、不重训链路，connector 一直 `disconnected`（开机那次就这样烧掉 6 秒再掉进 `port_type`
   兜底）。
3. HPD 轮询 `sleep 2 × 3` → `sleep 1 × 4`；`port_type` 兜底 `sleep 2` → `sleep 1`；
   `restore_video()` 返回 2 时置 `slow=0`，不再无意义慢重试。

实测（`usb/online=1`，连测 3 轮）：唤醒到 `DP connected` **1880 / 1883 / 1884 ms**。

### v1.4.0+fs3 —— 唤醒 11s → 4s（`usb/online=0` 工况）

fs2 只覆盖了「屏通过 Type-C 给平板供电」。若屏用独立电源、Type-C 不送 VBUS，HPD 路线会被
`RESTORE_REQUIRE_VBUS` 正确挡住（无 VBUS 上流就是 panic 路径），只能走 `port_type` 重枚举，
这条路原本有两段纯浪费：

1. `restore_video()` 直接 `return 2` 把活丢给看门狗，而看门狗要数满 2 个 strike 才动手
   （`18:21:45 wake` → `18:21:50 fault A` → `18:21:56 DP=1`，11 秒）。现在无 VBUS 时直接进
   `port_type` 兜底。
2. `sink` 之后 `sleep 1` 才写 `dual`，且每秒轮询。开环实测写 `sink` **0.0 秒**就 `disconnected`，
   那 1 秒是白等；轮询收到 0.3 s。`service.sh` 的 `virtual_replug()` 同步 `sleep 2` → `0.2`。

实测（`usb/online=0`）：唤醒到 `DP connected` **4.0 / 4.3 s**。

## 已知限制（三版共有）

- **4.5 秒是屏侧重训下限**：开环只写一个 `dual`、中间零等待，屏仍要 4.5 秒才 `connected`。
- `dpms` 与 `enabled` 这两个更轻的 DRM 属性在 SELinux 下都是 `Permission denied`，无法用
  「只停输出不断链」的办法绕过重训。
- 要更快只能「息屏不切断 DP」，那会牺牲隐私与功耗，未采纳。
- `service.sh` 三处无条件 `echo 1 > hpd`（`hz_boot`、`hz_reevaluate`、陈旧 `video_off` 清理）
  未加 VBUS 校验。屏没供电、线还插着时反复重启仍会踩到那条 panic 路径。

## 关于 v1.4.0-fs1 附件的重建说明

`v1.4.0-fs1` 最早发布的附件是 **48582 字节**，已在同日的两次覆盖发布中被删除，GitHub 不支持
恢复被删除的 Release 附件，本地也没有保留副本。

现在 Release 上的 **48563 字节**版本是从 tag `v1.4.0-fs1` 重新构建的：模块代码（`screenvid.sh`、
`service.sh`、`web/`、`module.prop`）与该 tag 逐字节一致，打包脚本固定了 zip 内的文件时间与权限，
因此可直接用来复现。19 字节的体积差来自 zip 元数据层面，无法进一步复现原始字节。若你需要
「和当时完全一样的文件」，唯一权威来源是 tag `v1.4.0-fs1` 本身。

## 校验方式

```bash
# 从任一版本重建，结果应与 Release 附件字节一致
git checkout v1.4.0-fs3 -- v1.4.0-fs3
python tools/build-zip.py v1.4.0-fs3
sha256sum dist/tab_dp_watchdog-v1.4.0-fs3.zip
```

打包脚本会把文本文件强制转为 LF（`core.autocrlf=true` 的 Windows 工作区是 CRLF，直接打包
会得到一份每行都带 `\r` 的脚本，在设备上必炸），并在收尾时复查包里是否残留 `\r`。
