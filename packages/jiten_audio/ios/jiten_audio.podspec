Pod::Spec.new do |s|
  s.name = 'jiten_audio'
  s.version = '0.1.0'
  s.summary = 'Native mixed playback for the Jiten iOS wrapper.'
  s.homepage = 'https://github.com/alexanderclin/jiten-wrapper-test'
  s.license = { :type => 'Unspecified' }
  s.author = 'Alexander Lin'
  s.source = { :path => '.' }
  s.source_files = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'
  s.swift_version = '5.0'
end
