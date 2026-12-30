# WristMemo 隐私政策

更新日期：2026-12-30

WristMemo 是一个 Apple Watch / iPhone 全天录音、在手机本地转成文字并整理成时间线的 App。我们（开发者）不运营任何服务器，不要求注册账号，不收集、不保存、也看不到你的任何数据。

## 数据保存在哪里

- **录音**：只保存在你的 Apple Watch 和 iPhone 上，在手机本地用苹果的语音识别转成文字。原始录音不会上传到任何地方。
- **转写、摘要、回顾、谈心记录**：保存在你 iPhone 本机的数据库里。
- **健康和位置数据**（可选）：只读取，保存在本机，用来在时间线上显示心率、压力估算、到访地点等。

## 什么时候会有数据离开你的手机

只在你主动开启以下功能时发生，而且都发往**你自己选择和配置的服务**，不经过我们：

1. **AI 摘要和助理**：你在设置里填写自己的 AI 服务（如 OpenAI、DeepSeek、Anthropic 或你自己的局域网模型）和 API Key 后，App 会把相关的**文字**（转写片段、摘要、回顾，以及你允许时的健康和位置背景）发给该服务，用来生成摘要和回答问题。从不发送录音。
2. **谈心语音对话**：你第一次开聊时会看到说明并需要同意。之后在谈心对话中，你说的话会实时发送到你自己填写 Key 的火山引擎（豆包语音）做识别，AI 的回复由它合成语音。不保存对话音频，只在本机保存文字记录。
3. **同步到 Mac**：你扫码配对自己的 Mac 后，转写和摘要等**文字**通过局域网点对点加密传到这台 Mac，不经过任何服务器，不同步录音。

这些第三方服务如何处理数据，以它们各自的隐私政策为准。

## 我们不做的事

- 不收集任何个人信息、使用数据或设备标识。
- 没有广告，没有第三方统计或追踪 SDK。
- 不出售、不共享你的数据。

## 删除数据

在 App 设置里可以设置原音保留期、清空助理聊天记录；关闭健康或位置开关会删除已保存的相关数据。删除 App 会删除手机上的全部数据。

## 儿童

WristMemo 不面向 13 岁以下儿童。

## 联系我们

有问题请在 https://github.com/Ericgood/wristmemo-sync/issues 提交。

---

# WristMemo Privacy Policy (summary)

WristMemo records audio on your Apple Watch / iPhone and transcribes it on device. The developer runs no servers, requires no account, and collects no data. Recordings never leave your devices. Text (never audio) is sent only to an AI service you configure with your own API key, if you enable AI features. In the optional "Talk" voice chat, after your consent, your speech is streamed to your own Volcengine account for recognition and speech synthesis; no conversation audio is stored. Optional Mac sync sends text only over an encrypted local-network connection to a Mac you pair. No ads, no analytics, no tracking. Contact: https://github.com/Ericgood/wristmemo-sync/issues
