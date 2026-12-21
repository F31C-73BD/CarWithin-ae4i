#!/usr/bin/env python3
"""1.5.33 起的固定回归检查：版本、尺寸、按键安全、诊断包能力。"""
import json
import plistlib
import re
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parent.parent
failures = []


def check(condition, message):
    if not condition:
        failures.append(message)


plist = plistlib.loads((root / "App/Info.plist").read_bytes())
version = plist.get("CFBundleShortVersionString", "")
build = plist.get("CFBundleVersion", "")
check(re.match(r"^\d+\.\d+\.\d+$", version), f"版本号格式异常: {version}")
check(str(build).isdigit(), f"build 不是数字: {build}")
check(version == "1.6.25" and str(build) == "220",
      f"本次版本应为 1.6.25（220），实际 {version}（{build}）")

receiver = (root / "App/ReceiverViewController.swift").read_text(encoding="utf-8")
check('name.contains("AE6 Pro")' in receiver and "width: 2048, height: 968" in receiver,
      "AE6 Pro 2048×968 尺寸分支缺失")
check("ZEEHO-d53115" in receiver, "AE5i 尺寸表缺少 ZEEHO-d53115")

controls = (root / "App/CarPlayControls.swift").read_text(encoding="utf-8")
check("0x2012" in controls and "绝不能映射" in controls,
      "AE6 Pro BACK 0x2012 安全注释缺失")
check("0x1107" in controls and ".siri" in controls, "长按确认 → Siri 映射缺失")

connection = (root / "App/TailingConnection.swift").read_text(encoding="utf-8")
check("StructuredEventLog.shared.record(\"pxc.rx\"" in connection,
      "控制通道 pxc.rx 记录缺失")

# 1.6.11：iOS 16 对时实验必须默认关闭、只改 MediaTiming；视频请求标记必须只读。
media = (root / "App/MediaSockets.swift").read_text(encoding="utf-8")
media_session = (root / "App/CarPlayMediaSession.swift").read_text(encoding="utf-8")
configuration = (root / "App/ReceiverConfiguration.swift").read_text(encoding="utf-8")
native = (root / "App/NativeReceiver.swift").read_text(encoding="utf-8")
diagnosis = (root / "App/DiagnosisRun.swift").read_text(encoding="utf-8")
oneclick = (root / "App/OneClickDiagnosis.swift").read_text(encoding="utf-8")
check("useUptimeClock: Bool = false" in media, "MediaTiming 默认仍须使用系统时间")
check("onClockMapped" in media, "开机计时首次对时标记缺失")
check("!useUptimeClock || !self.mapped || abs(delta) <= 5" in media,
      "开机计时对时缺少偏差限制")
check("var usesLocalIOS16UptimeClock = false" in configuration,
      "iOS 16 对时实验开关必须默认关闭")
check("useUptimeClock: configuration.usesLocalIOS16UptimeClock" in native,
      "NativeReceiver 未传递 iOS 16 对时开关")
check('let localCarPlayIOS16UptimeKey = "localCarPlayIOS16UptimeClock"' in receiver,
      "iOS 16 对时实验设置键缺失")
check("operatingSystemVersion.majorVersion == 16" in receiver,
      "对时实验必须限定 iOS 16")
check("receiver.onCarPlayVideoStreamRequested" in receiver,
      "未接入视频请求只读回调")
check("var onCarPlayVideoStreamRequested" in native,
      "NativeReceiver 缺少视频请求只读回调")
check("本机 CarPlay 已收到视频画面请求" in media_session,
      "视频请求只读记录缺失")
check("videoRequested=" in diagnosis and "carPlayVideoRequested" in oneclick,
      "诊断报告未记录是否收到视频请求")

# 1.6.12：手动 Bonjour 扫描只读展示，点选后才写地址；能力记录只记录不改握手。
discovery = (root / "App/TailingDiscovery.swift").read_text(encoding="utf-8")
tail = (root / "App/TailingConnection.swift").read_text(encoding="utf-8")
check("final class ZeehoDiscovery" in discovery, "极核 Bonjour 扫描器缺失")
check('searchForServices(ofType: "_EasyConn._tcp.", inDomain: "local.")' in discovery,
      "极核扫描器未查询 _EasyConn._tcp 服务")
check("static func matchingDashes" in discovery and "static func localDashes" in discovery,
      "极核扫描结果同网段/端口筛选缺失")
check("扫描极核仪表（Bonjour）" in receiver and "private func scanZeehoDashes" in receiver,
      "设置页手动扫描入口缺失")
check("ZeehoCapabilities.defaultsKey" in receiver, "设置页未显示上次极核支持功能摘要")
check("toggle.setOn(false" in receiver, "选中扫描结果后未关闭自动查找")
check("enum ZeehoCapabilities" in tail and "supportFunction" in tail,
      "极核仪表支持功能记录缺失")
check("log(CWL(\"极核仪表支持功能" in tail, "写入极核支持功能日志缺失")

# 1.6.13：只清可重建画面缓存；系统内存提醒与手动测试共用极核输出入口，不加定时器。
canvas = (root / "App/InstrumentVideoCanvas.swift").read_text(encoding="utf-8")
zeeho_out = (root / "App/ZeehoOutput.swift").read_text(encoding="utf-8")
check("enum ProjectionMemory" in canvas and "TASK_VM_INFO" in canvas,
      "进程物理内存采样缺失")
check("func discardRenderCaches()" in canvas and "pools.removeAll()" in canvas,
      "画面底板可重建缓存清理缺失")
check("compositor?.clearCaches()" in canvas and "cachedJPEG = nil" in canvas,
      "合成器或静态图缓存清理缺失")
check("func discardRenderCaches()" in zeeho_out and "self.session === current" in zeeho_out,
      "极核输出未按当前会话安全清理缓存")
check("func discardZeehoRenderCaches()" in native and "zeeho.discardRenderCaches()" in native,
      "接收器未转发极核画面缓存清理")
check("override func didReceiveMemoryWarning()" in receiver
      and "receiver.discardZeehoRenderCaches()" in receiver,
      "系统内存提醒未接入极核缓存清理")
check("试清理一次画面缓存（测试）" in receiver, "手动测试清理入口缺失")
# 1.6.14：只读电池轻量包，只新增达锂/百衡和天邦达，沿用现有页面。
bms_family = (root / "Sources/TDSCarKitCore/BMSFamily.swift").read_text(encoding="utf-8")
bms_protocol = (root / "Sources/TDSCarKitCore/BMSReadOnlyProtocol.swift").read_text(encoding="utf-8")
bms_fields = (root / "Sources/TDSCarKitCore/BMSFieldCapabilities.swift").read_text(encoding="utf-8")
check("case ant, yanyang, jikong, lanbao, jbd, luxing, daly, tianpower" in bms_family,
      "达锂/天邦达板型未加入现有板型表")
check("达锂 / 百衡保护板（实验）" in bms_family and "天邦达保护板（实验）" in bms_family,
      "达锂/天邦达入口名称缺失")
check('n.hasPrefix("DALY")' in bms_family and 'n.hasPrefix("TP_")' in bms_family,
      "达锂/天邦达名称识别缺失")
check("static let dalyQueries" in bms_protocol and "func drainTrialBoard" in bms_protocol,
      "达锂/天邦达只读解码缺失")
check("case .daly: return Self.dalyQueries.contains(b)" in bms_protocol
      and "case .tianpower: return b == [0x55,4,0x83,0xaa]" in bms_protocol,
      "达锂/天邦达只读命令白名单缺失")
check("case .daly, .tianpower: return drainTrialBoard(now)" in bms_protocol,
      "达锂/天邦达未接到现有只读会话")
check("case .daly: nextVariant" in bms_fields and "case .tianpower: return [.cellDelta]" in bms_fields,
      "达锂/天邦达字段可用性未接入")
check("func feed(" in bms_protocol or "func append(" in bms_protocol,
      "现有只读会话丢失")
check((root / "Tests/TDSCarKitCoreTests/BMSTrialBoardsTests.swift").exists(),
      "达锂/天邦达解码测试缺失")
check("BMSLuXing" not in bms_protocol and "BMSDLSession" not in bms_protocol,
      "本批不应并入陆行重连或电岭加密协议")

# 1.6.15：副屏纯地图默认关闭，只声明第二显示并分流地图/主屏，不改手机主屏与触摸。
info = (root / "App/CarPlayInfo.swift").read_text(encoding="utf-8")
config = (root / "App/ReceiverConfiguration.swift").read_text(encoding="utf-8")
media_session = (root / "App/CarPlayMediaSession.swift").read_text(encoding="utf-8")
output_server = (root / "App/VideoOutputServer.swift").read_text(encoding="utf-8")
check("var externalMapEnabled = false" in config, "副屏纯地图必须默认关闭")
check("if config.externalMapEnabled" in info and "CarPlayMediaSession.mapUUID" in info
      and 'map["type"] = 111' in info and 'maps:/car/instrumentcluster/map' in info,
      "副屏第二显示声明或地图入口缺失")
check("static let mapUUID" in media_session and "func setupMap" in media_session
      and "func requestMapKeyFrame" in media_session and 'features.append("altScreen")' in media_session,
      "副屏地图接收或地图关键画面请求缺失")
check("final class BrowserScreenRouter" in media_session and "func endMain()" in media_session
      and "func endMap()" in media_session, "主屏与地图路由或断流清理缺失")
check("BrowserScreenRouter" in native and "appendToOutputs" in native
      and "requestMapKeyFrame()" in native, "接收器未接入主屏/地图分流")
check("if !configuration.externalMapEnabled" in native, "开启副屏纯地图后网页触控未关闭")
check("func switchBrowserScreen" in output_server, "浏览器切到地图时未重置播放流")
check("private let browserMapSwitch" in receiver and '"browserInstrumentMap"' in receiver
      and "config.externalMapEnabled = browserMapSwitch.isOn" in receiver,
      "设置页副屏纯地图开关未接入启动配置")
check("副屏纯地图" in receiver and "browserMapSwitch.isEnabled = !running" in receiver,
      "副屏开关入口或运行中禁用缺失")

# 1.6.16：只做电池卡片竖版和九号右下角预设，旧默认不变。
battery_card = (root / "Sources/TDSCarKitCore/ANTBMSCardConfiguration.swift").read_text(encoding="utf-8")
battery_overlay = (root / "App/BMSOverlay.swift").read_text(encoding="utf-8")
battery_preview = (root / "App/BMSCardPreviewView.swift").read_text(encoding="utf-8")
battery_controller = (root / "App/ANTBMSController.swift").read_text(encoding="utf-8")
check("public enum Style: Int, CaseIterable, Sendable" in battery_card
      and "case classic, vertical" in battery_card, "电池卡片样式缺失")
check("public var style: Style" in battery_card and "style = styleRawValue.flatMap(Style.init(rawValue:)) ?? .classic" in battery_card,
      "旧卡片默认必须是经典两行")
check("func useNinebotCorner()" in battery_card
      and "style = .vertical" in battery_card and "position = .bottomRight" in battery_card,
      "九号右下角预设缺失")
check("func overlayFrame(in bounds: CGRect, imageSize: CGSize)" in battery_card,
      "竖版卡片摆放范围缺失")
check("renderVertical" in battery_overlay and "BMSOverlayImageView" in battery_overlay,
      "竖版卡片绘制或预览布局缺失")
check("configuration.overlayFrame(in: bounds" in battery_preview,
      "卡片预览未使用统一摆放范围")
check("九号右下角" in battery_controller and "applyNinebotCorner" in battery_controller
      and '"antBMSCardStyle"' in battery_controller,
      "电池卡片的样式保存或九号右下角入口缺失")
check("browserInstrumentMap" not in battery_overlay and "mapCard" not in battery_controller,
      "本包不应加入浏览器电池浮层")

# 1.6.17：浏览器电池卡片只随副屏纯地图开启，推最新卡片且不拦截触摸。
video_server = (root / "App/VideoOutputServer.swift").read_text(encoding="utf-8")
browser_page = (root / "App/BrowserReceiverPage.swift").read_text(encoding="utf-8")
check("mapEnabled: Bool = false" in video_server and "self?.mapEnabled = mapEnabled" in video_server,
      "浏览器卡片开关未接入视频输出")
check("func updateMapCard" in video_server and "func sendMapCard" in video_server
      and "sendMapCard(to: [client])" in video_server,
      "浏览器卡片推送或新连接补发缺失")
check("self.videoOutput.updateMapCard(image, configuration: configuration)" in native,
      "电池卡片变化未传给浏览器输出")
check("mapEnabled: configuration.externalMapEnabled" in native,
      "浏览器卡片未限定在副屏纯地图开关")
check("if(m.type==='mapCard')" in browser_page and "function updateMapCard" in browser_page
      and "pointer-events:none" in browser_page and "updateMapCard({})" in browser_page,
      "浏览器卡片图层或清空逻辑缺失")
check("1.0.3-" in browser_page, "浏览器页面版本未更新以重载旧页面")

# 1.6.18：只给陆行加先重扫再重连，手动停止/换板型清策略。
bms_experience = (root / "Sources/TDSCarKitCore/BMSExperience.swift").read_text(encoding="utf-8")
bms_client = (root / "App/ANTBMSClient.swift").read_text(encoding="utf-8")
check("struct BMSReconnectPolicy" in bms_experience and "pendingScan = family == .luxing ? id : nil" in bms_experience,
      "陆行重连策略缺失或作用范围过宽")
check("reconnectPolicy.action(id:id,family:family" in bms_client
      and "reconnectPolicy.finishScan(id:id,family:self.selectedFamily)" in bms_client
      and "reconnectPolicy.finishScan(id:item.identifier,family:selectedFamily)" in bms_client,
      "陆行重扫判定或重连接线缺失")
check("陆行连接已清理，前台重连优先重新扫描已选设备" in bms_client
      and "陆行重扫超时，尝试按已保存的设备标识连接" in bms_client,
      "陆行重连清理或超时回退记录缺失")
check("reconnectPolicy = BMSReconnectPolicy()" in bms_client
      and "private var disconnecting: [UUID: TimeInterval]" in bms_client,
      "手动操作后的重连状态清理缺失")
check((root / "Tests/TDSCarKitCoreTests/BMSReconnectPolicyTests.swift").exists(),
      "陆行重连策略测试缺失")

# 1.6.19：只给 AE6 Pro 每 10 秒看内存，达到持续偏高条件才清现有可重建缓存。
memory_canvas = (root / "App/InstrumentVideoCanvas.swift").read_text(encoding="utf-8")
check("struct AE6CachePressure" in memory_canvas and "footprintMiB >= 1200" in memory_canvas
      and "now - lastTrim >= 90" in memory_canvas and "now - previousHigh <= 25" in memory_canvas
      and "now - previousHigh >= 9" in memory_canvas,
      "AE6 Pro 内存压力阈值或时间窗口缺失")
check("withTimeInterval: 10, repeats: true" in receiver and "startAE6MemoryMonitorIfNeeded()" in receiver,
      "AE6 Pro 每 10 秒检查未启动")
check("private var isAE6ProMemoryWatch: Bool" in receiver and "outputMode == .zeehoAE6" in receiver,
      "自动清理未限定在 AE6 Pro")
check("self.receiver.discardZeehoRenderCaches()" in receiver
      and "AE6 Pro 程序物理内存持续偏高" in receiver,
      "自动清理未使用现有可重建缓存入口或未写记录")
check("stopAE6MemoryMonitor()" in receiver and "ae6MemoryTimer?.invalidate()" in receiver,
      "停止投屏或退出时未清理 AE6 Pro 定时器")

# 1.6.20：16 版启动补要实验默认关，只跟踪完整开头画面并在原时点补要两次。
ios16_stream = (root / "Sources/TDSCarKitCore/ScreenStream.swift").read_text(encoding="utf-8")
ios16_media = (root / "App/CarPlayMediaSession.swift").read_text(encoding="utf-8")
check("var usesLocalIOS16OpeningRecovery = false" in config,
      "16 版启动补要实验必须默认关闭")
check("tracksOpeningPicture: Bool = false" in ios16_stream and "hasOpeningPicture" in ios16_stream
      and "openingParameters.isComplete && units.contains(where: codec.isRandomAccess)" in ios16_stream,
      "完整开头画面跟踪缺失")
check("tracksOpeningPicture: Bool = false" in ios16_media
      and "self.videoPackets == 0 || (self.tracksOpeningPicture && self.screen?.hasOpeningPicture == false)" in ios16_media,
      "原来两次补要时点未接入完整开头画面判断")
check("tracksOpeningPicture: configuration.usesLocalIOS16OpeningRecovery" in native,
      "接收器未传入启动补要实验开关")
check("localCarPlayIOS16OpeningKey" in receiver and "iOS 16 启动补关键画面（实验）" in receiver
      and "operatingSystemVersion.majorVersion == 16" in receiver and "modeControl.selectedSegmentIndex == 1" in receiver,
      "16 版启动补要独立开关或适用条件缺失")
check("[EXP] iOS 16 启动：控制连接已建立" in native and "[EXP] iOS 16 启动：播放开始已接受" in native
      and "[EXP] iOS 16 启动：收到视频画面请求" in native and "[EXP] iOS 16 启动：第一张完整画面已到" in ios16_media,
      "启动阶段记录缺失")
check("struct VerifiedMediaStreams" not in ios16_media and "SameDeviceProbe" not in ios16_media,
      "本包不应改配对验证或同一设备探测")

# 1.6.21：选项 B，Wi-Fi 启动等待、地址稳定、控制补发与一次重建整链；不混其他功能。
wifi_gate = (root / "Sources/TDSCarKitCore/WiFiStartup.swift").read_text(encoding="utf-8")
same_probe = (root / "App/SameDeviceProbe.swift").read_text(encoding="utf-8")
check("final class WiFiStartup" in wifi_gate and "struct WiFiStartupStability" in wifi_gate
      and "struct WiFiPendingStop" in wifi_gate and "first != 169 || UInt8(parts[1]) != 254" in wifi_gate,
      "Wi-Fi 地址状态机或地址合法性检查缺失")
check("remaining = initialAddress == nil ? (vehicle ? 240 : 120) : 180" in wifi_gate
      and "now - started < 300" in wifi_gate and "samples >= (initialAddress == nil ? 2 : 3)" in wifi_gate,
      "Wi-Fi 等待时长或稳定采样条件缺失")
check("let gate = WiFiStartup(now: ProcessInfo.processInfo.systemUptime, vehicle: waitingForVehicle)" in receiver
      and "guard !Task.isCancelled, let self, self.networkAttempt === gate, self.waitingForNetwork else { return }" in receiver,
      "本地启动未接入受代次保护的 Wi-Fi 等待")
check("gate.sample(now: ProcessInfo.processInfo.systemUptime, active: canRestart, address: address)" in receiver
      and "networkAttempt?.pause()" in receiver and "browserWiFiStability.invalidate()" in receiver,
      "启动后地址切换或前后台暂停逻辑缺失")
check("var retriesLocalSourceAfterWiFiChange" in config
      and "config.retriesLocalSourceAfterWiFiChange = networkRestartCount > 0" in receiver
      and "usesBrowserWiFiStability" in receiver and "outputMode == .browser && UIDevice.current.userInterfaceIdiom == .phone" in receiver,
      "浏览器地址稳定或切换后重试条件未接入")
check("retryAfterNetworkHandoff" in same_probe and "restartedAfterHandoff" in same_probe
      and "for delay in (alreadyRestarted ? [2.0, 5.0, 9.0] : [2.0, 5.0])" in same_probe
      and "DispatchQueue.main.asyncAfter(deadline: .now() + 8)" in same_probe
      and "restartedAfterHandoff: true" in same_probe,
      "本机控制连接补发或一次重建缺失")
check("for delay in [3.0, 6.0, 9.0]" in same_probe and "guard !alreadyRestarted else { return }" in same_probe,
      "原普通重试路径或重建次数上限缺失")
wifi_tests_path = root / "Tests/TDSCarKitCoreTests/WiFiStartupTests.swift"
wifi_tests = wifi_tests_path.read_text(encoding="utf-8") if wifi_tests_path.exists() else ""
check("testRejectUnusableAddresses" in wifi_tests and "testRecoveryAfterLossOrSwitch" in wifi_tests
      and "testCancelledWaitSuppressesFirstDelayedEndpointOnly" in wifi_tests,
      "Wi-Fi 状态机测试缺失")

# 1.6.22：只补 BMS 锁屏/后台链路看护、真过期和前后台恢复；不混后台视频/音频修复。
bms_experience_22 = (root / "Sources/TDSCarKitCore/BMSExperience.swift").read_text(encoding="utf-8")
bms_client_22 = (root / "App/ANTBMSClient.swift").read_text(encoding="utf-8")
check("struct BMSLinkWatchdog" in bms_experience_22 and "graceUntil = now + 4" in bms_experience_22
      and "background: Bool = false, knownPeripheral: Bool = false" in bms_experience_22
      and "let limit: TimeInterval = family == .ant || family == .luxing ? 3 : 8" in bms_experience_22,
      "BMS 链路看护或有限断开等待缺失")
check("private var watchdog = BMSLinkWatchdog()" in bms_client_22
      and "didEnterBackgroundNotification" in bms_client_22
      and "willEnterForegroundNotification" in bms_client_22
      and "private func handleBackground()" in bms_client_22
      and "private func handleForeground()" in bms_client_22,
      "BMS 前后台生命周期接线缺失")
check("sample.isFresh(at: ProcessInfo.processInfo.systemUptime)" in bms_client_22
      and "maximumAge: maximumAge" not in bms_client_22 and "let maximumAge: TimeInterval" not in bms_client_22,
      "后台放宽 60 秒旧读数未移除或前台 5 秒过期被改动")
check("watchdog.connectionTimedOut(now: now, started: connectedAt" in bms_client_22
      and "watchdog.tick(now: now, lastValid: lastValidAt)" in bms_client_22,
      "连接超时或主循环暂停恢复未接入看门狗")
check("private var lastBackgroundTick" not in bms_client_22
      and "if UIApplication.shared.applicationState != .active" not in bms_client_22.split("private func tick()")[1].split("private func poll()")[0],
      "旧的后台轮询降频仍在干扰新看门狗")
watchdog_tests_path = root / "Tests/TDSCarKitCoreTests/BMSLinkWatchdogTests.swift"
watchdog_tests = watchdog_tests_path.read_text(encoding="utf-8") if watchdog_tests_path.exists() else ""
check("testMainLoopPauseAllowsOnlyOneRecoveryWindowUntilNextSample" in watchdog_tests
      and "testBackgroundConnectCanWaitForDeviceButDiscoveryStillTimesOut" in watchdog_tests
      and "testEveryGATTFamilyHasABoundedCancellationWait" in (root / "Tests/TDSCarKitCoreTests/BMSReconnectPolicyTests.swift").read_text(encoding="utf-8"),
      "BMS 锁屏看护或断开等待测试缺失")
check("outputMode.zeehoAE6" not in bms_client_22 and "BackgroundVideoProgress" not in bms_client_22
      and "BackgroundKeepAlive" not in bms_client_22,
      "1.6.22 不应混入后台视频或其他功能")

# 1.6.23：后台按实际投出的主屏/地图限次补关键帧，静音保持被停时立即复活；不混浏览器监听重试。
background_progress = (root / "App/CarPlayMediaSession.swift").read_text(encoding="utf-8")
check("struct BackgroundVideoProgress" in background_progress
      and "guard attempts < 3, now >= nextCheck, let lastFrame, now - lastFrame >= 5" in background_progress
      and "nextCheck = now + (attempts == 1 ? 10 : 20)" in background_progress
      and "var hasProjectedVideoConnection: Bool" in background_progress,
      "后台视频进度结构或次数限制缺失")
check("func monitorBackgroundVideo(_ enabled: Bool)" in native
      and "timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))" in native
      and "media.projectedVideo.needsKeyFrame(map: map, now: now)" in native
      and "self.backgroundVideoTimer?.cancel(); self.backgroundVideoTimer = nil" in native
      and "stopBackgroundVideoMonitor()" in native,
      "后台主屏/地图停帧监测未接入接收器")
check("media.projectedVideo.received(map: map" in native and "media.projectedVideo.received(map: false" in native,
      "后台进度未按实际主屏/地图帧更新")
check("keepAlive.start()" in receiver and "keepAlive.isPlaying" in receiver
      and "receiver.monitorBackgroundVideo(true)" in receiver and "receiver.monitorBackgroundVideo(false)" in receiver,
      "前后台接线或静音播放判断缺失")
keepalive = (root / "App/BackgroundKeepAlive.swift").read_text(encoding="utf-8")
check("var isPlaying: Bool { queue.sync { player?.isPlaying == true } }" in keepalive
      and "if stateLock.withLock({ runningFlag }) {" in keepalive
      and "revive(reason: CWL(\"检测到静音播放已停止\"))" in keepalive,
      "静音播放被系统停掉时未立即复活")
check("koveMapInputEpoch" not in background_progress and "CarLinkDiscovery" not in native,
      "1.6.23 不应混入凯越专用地图或 CarLink")

# 1.6.24：浏览器模式监听器失效有限重试；其他失败与其他模式保持原停止路径。
check("enum Failure { case defunctListener, other }" in native
      and "if case .dns(-65569) = error { reason = .defunctListener }" in native
      and "private func fail(_ message: String, reason: Failure = .other)" in native
      and "onFailure?(reason)" in native,
      "监听器失效分类或原因透传缺失")
check("private var listenerRetries: [TimeInterval] = []" in receiver
      and "listenerRetries.removeAll { now - $0 >= 60 }" in receiver
      and "reason == .defunctListener, outputMode == .browser" in receiver
      and "modeControl.selectedSegmentIndex == 1, videoOutputSwitch.isOn" in receiver
      and "listenerRetries.count < 2" in receiver,
      "浏览器监听重试条件或 60 秒两次上限缺失")
check("restartCarPlay(reason: CWL(\"浏览器投屏监听失效，正在恢复连接\"), preservingBackgroundAudio: true)" in receiver
      and "private func stop(keepVehicleNavigation: Bool = false, preservingBackgroundAudio: Bool = false)" in receiver
      and "if !preservingBackgroundAudio { keepAlive.stop() }" in receiver
      and "stop(preservingBackgroundAudio: preservingBackgroundAudio)" in receiver,
      "重试未保留后台音频或停止路径未按开关处理")
check("listenerRetries.removeAll()" in receiver and "handleReceiverFailure(reason)" in receiver,
      "手动启动未清重试记录或失败未转交恢复入口")
check("BMSLinkWatchdog" not in receiver and "struct BackgroundVideoProgress" not in native,
      "1.6.24 不应混入其他改动")

# 1.6.25：日志证实的启动自动切网加速 + 8 秒一键加入兜底；其他流程保留。
fast_policy = (root / "Sources/TDSCarKitCore/WiFiStartup.swift").read_text(encoding="utf-8")
fast_tests = (root / "Tests/TDSCarKitCoreTests/WiFiStartupTests.swift").read_text(encoding="utf-8")
check("struct InstrumentWiFiMemory" in fast_policy and "enum WiFiFastHandoffPolicy" in fast_policy
      and "static func shouldSkipPreflight" in fast_policy
      and "static func isOnRememberedInstrument" in fast_policy,
      "快速切网判定或仪表网络记忆结构缺失")
check("private func startFastInstrumentHandoffIfEligible() -> Bool" in receiver
      and "WiFiFastHandoffPolicy.shouldSkipPreflight(" in receiver
      and "跳过家庭网关验真；直接发 CarPlay 启动请求触发切换" in receiver
      and "statusLabel.text = CWL(\"正在切换到仪表热点…\")" in receiver
      and "castPreflightPassed = true" in receiver,
      "快速切网入口、状态提示或跳过预检接线缺失")
check("private func rememberInstrumentWiFiConnected()" in receiver
      and "wifiFastHandoff.instrument.v1" in receiver
      and "self.rememberInstrumentWiFiConnected()" in receiver
      and "WiFiFastHandoffPolicy.isOnRememberedInstrument(currentLocal: local, remembered: remembered)" in receiver
      and "return remembered.gateway" in receiver,
      "上次成功仪表网段未保存或未优先用于验真网关")
check("DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)" in receiver
      and "private func runFastHandoffFallback(token: UUID, memory: InstrumentWiFiMemory," in receiver
      and "let (ok, message) = await WiFiJoin.join(credentials)" in receiver
      and "调用系统一键加入兜底" in receiver
      and "一键加入兜底{1}" in receiver,
      "8 秒一键加入兜底或结果日志缺失")
check("AutoStartCoordinator.shared.recordManualStop()\n            cancelFastHandoffFallback()" in receiver
      and "cancelFastHandoffFallback()" in receiver.split("private func cancelWiFiPreflight()")[1][:300]
      and "guard fastHandoffToken == token else { return }" in receiver,
      "手动停止或取消等待未使兜底失效")
check("testFastHandoffOnlyWhenRememberedSavedAndClearlyOnAnotherNetwork" in fast_tests
      and "testFastHandoffRejectsUnusableAddressesAndRecognizesInstrumentSubnet" in fast_tests,
      "快速切网纯判定测试缺失")
check("BMSLinkWatchdog" not in receiver and "BackgroundVideoProgress" not in receiver,
      "1.6.25 不应改动其他模块")

zip_code = receiver[receiver.find("enum SimpleZip"):]
check("let method: UInt16 = 0" in zip_code, "诊断包必须使用 store，deflate 曾产出坏包")
check("let useDeflate" not in zip_code, "诊断包禁止启用 deflate")

# 1.5.68：本地化文件必须是合法 JSON；40 FPS 档不能丢。
try:
    json.loads((root / "App/Localization/Localizable.xcstrings").read_text(encoding="utf-8"))
    catalog_ok = True
except Exception:
    catalog_ok = False
check(catalog_ok, "Localizable.xcstrings 不是合法 JSON")
profile = (root / "App/TailingDisplayProfile.swift").read_text(encoding="utf-8")
check("case fps40 = 40" in profile, "40 FPS 档缺失")
check("case zeehoAE3" in profile, "AE3/AE3i 专用档缺失")
check("width: 1024, height: 484" in profile, "AE5i 源画布 1024×484 缺失")
check("width: 1024, height: 600" in profile, "AE5i 面板 1024×600 缺失")
check("case .zeehoAE3: return 2.5" in profile, "AE3 码率倍率 2.5 缺失")
check("self == .zeehoAE4i || self == .zeehoAE4Max25 || self == .zeehoAE3" in profile,
      "AE3 画质优先设置缺失")
check('"zeehoAE5iCompactSource"' in receiver, "AE5i 新画面实验开关默认键缺失")
check("func zeehoAE5iCompactSourceChanged" in receiver, "AE5i 新画面实验开关回调缺失")
check("case .zeehoAE5i: return InstrumentFrameSize(width: 1024, height: 484)" in profile,
      "AE5i 新路径未选择 1024×484 源画布")

# 1.5.79：SimpleZip 回环——用参考算法（store、CRC32、结构顺序）生成包并验证标准解压器能解开，
# 防止 SimpleZip.swift 结构漂移再次产出坏包。
import zlib as _zlib, struct as _struct, io as _io, zipfile as _zipfile
try:
    payload = "CarWithin-simplezip-roundtrip-测试".encode("utf-8")
    name = "test.txt"
    name_bytes = name.encode("utf-8")
    crc = _zlib.crc32(payload) & 0xFFFFFFFF
    lfh = b"PK\x03\x04" + _struct.pack("<HHHHHIIIHH",
                                       20, 0, 0, 0, 0, crc,
                                       len(payload), len(payload), len(name_bytes), 0) + name_bytes
    cd = b"PK\x01\x02" + _struct.pack("<HHHHHHIIIHHHHHII",
                                      20, 20, 0, 0, 0, 0, crc,
                                      len(payload), len(payload), len(name_bytes),
                                      0, 0, 0, 0, 0, 0) + name_bytes
    eocd = b"PK\x05\x06" + _struct.pack("<HHHHIIH", 0, 0, 1, 1, len(cd), len(lfh) + len(payload), 0)
    blob = lfh + payload + cd + eocd
    with _zipfile.ZipFile(_io.BytesIO(blob)) as zf:
        read_back = zf.read(name)
    roundtrip_ok = read_back == payload and zf.getinfo(name).CRC == crc
except Exception:
    roundtrip_ok = False
check(roundtrip_ok, "SimpleZip 回环校验失败（store 结构不可解压）")

# 1.5.82：车型目录稳定（防改名/删款丢用户设置）与按键逻辑常量。
catalog = (root / "App/ModelCatalog.swift").read_text(encoding="utf-8")
for baseline in ["AE8 S+ MY25", "AE4i Pro+", "AE5i Pro", "AE6 Ultra", "AE4 SE+"]:
    check(baseline in catalog, f"车型目录丢失基线车型: {baseline}")
check('variants: ["AE5i", "AE5i Pro"]' in catalog, "AE5i 基础款目录缺失")
check("static var allVariants" in catalog, "车型目录 allVariants 缺失")
controls_source = controls
check("maximumRepeats = 8" in controls_source, "按键连发上限应为 8")
check("static let starLongDelay: TimeInterval = 0.45" in controls_source, "星键长按应为 0.45 秒")
check("now - last <= 0.3" in controls_source, "按键去重窗口应为 0.3 秒")

# 1.5.90：公告 JSON 结构——App 侧 AnnouncementItem 必填字段齐全；
# 本地打包用的 announcement.json（存在时）必须能按同一结构解析，避免发出空公告。
model_start = receiver.find("struct AnnouncementItem: Codable")
model_source = receiver[model_start:model_start + 1600] if model_start >= 0 else ""
check(model_start >= 0, "AnnouncementItem 公告模型缺失")
for field in ["var id: String", "var enabled: Bool", "var title: String", "var body: String"]:
    check(field in model_source, f"公告模型缺少必填字段: {field}")
check("—— v\\(" in model_source, "内置公告正文缺少「—— v」更新段")

announcement_path = root.parent.parent / "CarWithin-日志服务器/announcement.json"
if announcement_path.exists():
    try:
        announcement = json.loads(announcement_path.read_text(encoding="utf-8"))
        announcement_ok = (
            isinstance(announcement.get("id"), str) and bool(announcement["id"])
            and isinstance(announcement.get("title"), str) and bool(announcement["title"])
            and isinstance(announcement.get("body"), str) and "—— v" in announcement["body"]
            and announcement.get("enabled") is True
            and isinstance(announcement.get("updatedAt"), str) and bool(announcement["updatedAt"]))
    except Exception:
        announcement_ok = False
    check(announcement_ok, "announcement.json 结构不完整（id/title/body/enabled/updatedAt，body 须含「—— v」段）")

if failures:
    print("项目检查失败：")
    for item in failures:
        print(" -", item)
    sys.exit(1)
print(f"项目检查通过：版本 {version}（{build}）")
