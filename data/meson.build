install_data('catalog.json', install_dir: datadir / 'oculus-models')

# Runs OpenVINO models (the NPU) the way llama-server runs GGUF ones; the service starts it when a model is laid out for OpenVINO
install_data('oculus-models-openvino', install_dir: get_option('bindir'), install_mode: 'rwxr-xr-x')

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

install_data('com.oculusdesktop.ai.gschema.xml', install_dir: datadir / 'glib-2.0' / 'schemas')
gnome = import('gnome')
gnome.post_install(glib_compile_schemas: true)
