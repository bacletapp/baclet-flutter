Pod::Spec.new do |s|
  s.name             = 'baclet_push'
  s.version          = '0.1.1'
  s.summary          = 'Push notifications for Flutter apps built on Baclet.'
  s.homepage         = 'https://baclet.app'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Baclet' => 'hello@baclet.app' }
  s.source           = { :path => '.' }
  s.source_files     = 'baclet_push/Sources/baclet_push/**/*.swift'
  s.dependency 'Flutter'
  s.platform         = :ios, '12.0'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
end
