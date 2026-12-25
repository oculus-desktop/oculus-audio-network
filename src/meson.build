rules_sources = files('Rules.vala', 'Chains.vala', 'CastProtocol.vala', 'Stream.vala')
service_sources = files('Link.vala', 'Proxy.vala', 'Service.vala', 'Enhance.vala', 'Mpris.vala', 'Cast.vala')

daemon = executable(
    'com.oculusdesktop.audionetwork',
    rules_sources, service_sources, files('Main.vala'),
    dependencies: deps + [dependency('gio-unix-2.0')],
    install: true
)
