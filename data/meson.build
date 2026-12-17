systemd_user_unit_dir = get_option('systemduserunitdir')
if systemd_user_unit_dir != 'no'
    if systemd_user_unit_dir == ''
        systemd_user_unit_dir = dependency('systemd').get_variable('systemduserunitdir', pkgconfig_define: ['prefix', prefix])
    endif

    unit_config = configuration_data()
    unit_config.set('bindir', bindir)
    configure_file(
        input: 'com.oculusdesktop.audionetwork.service.in',
        output: 'com.oculusdesktop.audionetwork.service',
        configuration: unit_config,
        install_dir: systemd_user_unit_dir
    )

    configure_file(
        input: 'com.oculusdesktop.AudioNetwork1.service.in',
        output: 'com.oculusdesktop.AudioNetwork1.service',
        configuration: unit_config,
        install_dir: datadir / 'dbus-1' / 'services'
    )
endif

install_data('com.oculusdesktop.audionetwork.gschema.xml', 'com.oculusdesktop.audioenhance.gschema.xml',
             install_dir: datadir / 'glib-2.0' / 'schemas')
gnome.post_install(glib_compile_schemas: true)
