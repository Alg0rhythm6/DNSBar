<h1 align="center">DNSBar</h1>
<p align="center">住在 macOS 菜单栏里的 DNS 缓存与分流工具。</p>
<p align="center">
  <a href="https://github.com/Alg0rhythm6/DNSBar/actions/workflows/ci.yml"><img src="https://github.com/Alg0rhythm6/DNSBar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT 许可证"></a>
</p>
<p align="center"><a href="README.md">English</a> | 简体中文</p>

DNSBar 在 `127.0.0.1:53` 回答 DNS 查询，把结果缓存在本机，并可以替你管理系统的 DNS 设置。用 Swift 编写，没有第三方依赖。

## 功能

- **上游竞速**：通过 DoH、UDP 或 TCP 同时查询所有上游，采用最先返回的有效回答。
- **持久缓存**：最多 100 万条，可设置最小 TTL，可选择先用过期结果再后台更新，重启后仍然保留。
- **DNS 分流**：当前配置中的内部域名只交给网络 DNS。手动指定的配置优先。自动选择时，同名 Wi-Fi 优先使用同时匹配搜索域的配置，条件相同时按列表顺序选择。读不到 Wi-Fi 名称而几个配置的搜索域相同时，其余候选配置的内部域名也只交给网络 DNS。
- **提前刷新**：常用域名快过期时在后台更新。公共域名的使用历史所有网络共用；内部域名另外保存，只在对应的网络里刷新。缓存已满时只更新已有的记录，不加入新的。
- **Wi-Fi 登录页**：`captive.apple.com` 固定交给当前网络的 DNS；登录页打不开时可以“暂停 5 分钟”，所有查询都直接交给它。
- **安全接管**：修改系统 DNS 之前先保存原设置，退出、关闭接管或 App 崩溃时恢复。
- 界面支持中文和英文。

## 要求

- macOS 27 或更高版本
- 编译需要 Xcode 27
- Apple Development 或 Developer ID 证书：管理员辅助程序只接受同一团队签名的 App

## 下载

[Releases](https://github.com/Alg0rhythm6/DNSBar/releases) 页面的 `.dmg` 由 GitHub Actions 构建，没有开发者证书签名，也没有经过 Apple 公证。先用 `.sha256` 文件核对，再把 DNSBar 拖进“应用程序”。

**只想打开**：去掉下载标记，这会跳过 macOS 对这个 App 的检查：

```sh
xattr -dr com.apple.quarantine /Applications/DNSBar.app
```

直接下载的版本**不能接管系统 DNS**，只能看看界面和使用本地测试端口。

**想用完整功能**：打开之前，再用自己的 Apple Development 证书重新签名（可以在 Xcode 的账号设置里创建）：

```sh
codesign -f -o runtime --preserve-metadata=identifier,entitlements -s "Apple Development" /Applications/DNSBar.app/Contents/MacOS/DNSBarHelper /Applications/DNSBar.app
```

如果提示证书不唯一（ambiguous），运行 `security find-identity -v -p codesigning`，改用那串 40 位编号。重签后的 App 不要发给别人，签名里有你的个人信息。

## 编译和安装

```sh
git clone https://github.com/Alg0rhythm6/DNSBar.git
cd DNSBar
./build.sh
ditto build/DNSBar.app /Applications/DNSBar.app
open /Applications/DNSBar.app
```

`build.sh` 使用找到的第一个合适的证书，可以用 `SIGN_IDENTITY` 指定另一个。没有证书时用 `SIGN_IDENTITY=-` 也能编译，但不能接管系统 DNS。

第一次接管系统 DNS 时，macOS 会要求你在系统设置里允许后台辅助程序。

## 测试

```sh
swift test
swift test --sanitize=thread
dig @127.0.0.1 example.com            # 已接管系统 DNS 时
dig @127.0.0.1 -p 1053 example.com    # 在设置里打开“本地测试端口”后
```

如果 `swift test` 找不到 Testing 模块，请指定使用 Xcode：`export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。

## 工作方式

| 路径 | 作用 |
|---|---|
| `Sources/DNSCore` | DNS 报文、缓存、上游竞速、分流、UDP/TCP 监听 |
| `Sources/DNSBar` | 菜单栏和设置界面，以当前用户运行，不开沙盒 |
| `Sources/DNSBarHelper` | root 辅助程序，只负责打开 53 端口、修改和恢复系统 DNS |
| `Sources/HelperShared` | App 与辅助程序共用的代码，包括备份和恢复 |
| `Sources/Localization` | `tr("中文", "English")`，两种语言必须同时提供 |

- 交给系统的 TTL 默认最长 60 秒，可以在设置里改（1–86400 秒）。macOS 自己也有一层缓存，记得太久会让清除、刷新和暂停迟迟不生效。DNSBar 自己不缓存的回答，例如暂停期间的、局域网名称和 `captive.apple.com`，始终不超过 60 秒。其余的 DNSBar 仍按设置的时间保存。
- 只有 IPv4 或只有 IPv6 地址时，另一种“没有地址”的回答按最小 TTL 延长，延长部分不超过已有地址的有效期，不受“没有地址”设置影响。其他否定回答默认遵循上游 TTL，可以分别设置“没有地址”“没有其他类型的记录”和“域名不存在”的最短保存时间。经过别名（CNAME）的回答同样处理，但两种地址的别名必须指向同一处。上游没有给出有效期的否定回答不缓存。
- 最小 TTL 延长了上游标记为已验证（AD）的回答时，会去掉这个标记。返回过期缓存时同样去掉。
- 局域网名称（`printer`、`*.local`、`*.lan`、`*.internal`、`*.home.arpa` 等）和私有地址的反向查询只交给当前网络的 DNS，也不缓存。分流配置里写明的内部域名按配置处理。
- 没有网络时的失败不缓存。
- 删除分流配置时，它的缓存和内部域名历史也一并删除。
- 接管期间在系统设置里加了别的 DNS 地址时，恢复只去掉 `127.0.0.1`，保留你加的地址。
- 切网中断的内部 DNS 查询只会在新网络仍有匹配的内部路由时重试，否则返回 `SERVFAIL`。新请求按当前网络规则处理。
- 缩短失败缓存时间时，内存和快照中的 `SERVFAIL` 记录也会按原写入时间重新计算上限。
- 旧备份没有服务编号时，只有服务名称在所有网络位置中唯一才会自动恢复；如果它的 DNS 已被改成别的地址，就保留现在的设置并清掉备份。其他情况保留备份，等待人工核对。
- 带 ECS、CD 或非递归的查询直接转发，不缓存。
- DoH 上游的主机名通过当前网络的 DNS 解析，也可以指定普通 DNS。这一步不加密。
- 接管期间的原设置保存在 `/Library/Application Support/DNSBar/dns-backup.json`。只要它还在，系统 DNS 就可能指向本机，App 不会停止监听 53 端口。
- 图标由 `Sources/DNSBar/Brand.swift` 绘制，修改后运行 `scripts/make-icon.sh` 重新生成。

## 隐私

DNSBar 不收集任何数据。设置、缓存和常用域名只保存在 `~/Library/Application Support/DNSBar`，缓存和历史文件只有你自己能读取。查询会发给你设置的上游（默认是 Cloudflare 和 Google）或当前网络的 DNS。定位权限是可选的，只用来读取 Wi-Fi 名称。

## 参与

欢迎提交 issue 和 pull request。修复问题时请附上测试，新增的界面文字请同时提供中英文。安全问题请看 [SECURITY.md](SECURITY.md)。

## 许可证

[MIT](LICENSE)
