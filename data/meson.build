install_data('catalog.json', install_dir: datadir / 'oculus-models')


service_conf = configuration_data()
service_conf.set('libexecdir', libexecdir)

# Started on demand by the first call to com.oculusdesktop.Models1, not at sign-in
configure_file(
    input: 'com.oculusdesktop.Models1.service.in',
    output: 'com.oculusdesktop.Models1.service',
    configuration: service_conf,
    install_dir: datadir / 'dbus-1' / 'services',
)
configure_file(
    input: 'oculus-models.service.in',
    output: 'oculus-models.service',
    configuration: service_conf,
    install_dir: prefix / 'lib' / 'systemd' / 'user',
)

# Run by systemd-tmpfiles-setup.service in each user's session
install_data('oculus-models.tmpfiles.conf',
    rename: 'oculus-models.conf',
    install_dir: datadir / 'user-tmpfiles.d',
)

install_data('com.oculusdesktop.ai.gschema.xml', install_dir: datadir / 'glib-2.0' / 'schemas')
gnome = import('gnome')
gnome.post_install(glib_compile_schemas: true)
