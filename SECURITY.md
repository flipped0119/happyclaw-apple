# 安全策略

## 报告漏洞

请**不要**在公开 Issue、Pull Request 或讨论区里描述安全漏洞。

只通过 GitHub 私密安全公告报告：打开本仓库的 [Security → Report a vulnerability](https://github.com/flipped0119/happyclaw-apple/security/advisories/new)，填写后只有你和维护者能看到。

报告里请写：

- 影响的平台和版本（iOS / iPadOS / macOS，App 版本与 Build 号）；
- 复现步骤或概念验证；
- 可能的影响（例如凭据泄露、越权访问其他工作区、绕过 Face ID 锁）。

请先去掉真实的服务器地址、Token、Cookie、账号和聊天内容，用占位符代替。

## 处理流程

维护者确认收到后会在公告里与你讨论；确认是漏洞后在私有分支修复，随下一次 TestFlight / macOS 版本发布，再公开公告并致谢（你不希望署名的除外）。

## 范围

- 本仓库的 iOS、iPadOS、macOS 客户端代码与 CI 配置。
- 服务端（API、Agent Runner、Web）的漏洞请到 [服务端仓库](https://github.com/flipped0119/happyclaw) 的安全公告报告。
