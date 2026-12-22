rules_sources = files('Rules.vala', 'Chains.vala', 'CastProtocol.vala', 'Stream.vala')

executable(
    'com.oculusdesktop.audionetwork',
    rules_sources, files('Link.vala', 'Proxy.vala', 'Service.vala', 'Enhance.vala', 'Mpris.vala', 'Cast.vala', 'Main.vala'),
    dependencies: deps + [dependency('gio-unix-2.0')],
    install: true
)
