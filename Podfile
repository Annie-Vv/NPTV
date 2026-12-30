platform :ios, '15.0'
use_frameworks!

target 'NPTV' do
  # 锁死版本：'~> 3.6' 在 CocoaPods trunk 上解析到的是 3.7.5（3.x 最新正式版，4.0.0a* 是预发布不会被选中），
  # 按 2026-12-30 trunk 的版本列表，2.3.x 的 CI 构建解析到的应是它。写死避免上游发新版时 CI 悄悄换掉 VLC 内核。
  pod 'MobileVLCKit', '3.7.5'
end

post_install do |installer|
  installer.pods_project.targets.each do |t|
    t.build_configurations.each do |c|
      c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
      c.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
    end
  end
end
