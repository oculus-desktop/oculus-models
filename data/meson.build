install_data('catalog.json', install_dir: datadir / 'oculus-models')

systemd_user_dir = prefix / 'lib' / 'systemd' / 'user'
configure_file(
    input: 'oculus-models.service.in',
    output: 'oculus-models.service',
    configuration: {'libexecdir': libexecdir},
    install_dir: systemd_user_dir,
)
