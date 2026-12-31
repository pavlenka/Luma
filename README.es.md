# Luma · Tus fotografías, en tus carpetas
[Descargar para Mac](https://apps.prasoft.es/descargas/luma/) · [English](README.md) · [Versiones](CHANGELOG.md)

![Rejilla de prueba](docs/grid.png)

Explora carpetas locales, filtra archivos RAW compatibles e importa fotos de tarjetas SD con detección de duplicados. Pulsa G para alternar entre rejilla y visor y F para ver a pantalla completa.

![Metadatos](docs/viewer.png)

## Instalación
Necesitas un Mac con chip de Apple y macOS 14 o posterior. Verifica el SHA-256 de la descarga en [Releases](https://github.com/pavlenka/Luma/releases), abre el DMG y arrastra Luma a Aplicaciones. La firma es ad hoc y Apple no ha notarizado la aplicación. Consulta la [guía de Apple](https://support.apple.com/es-es/102445) si macOS bloquea la apertura.

El catálogo y las miniaturas son locales. La Papelera afecta a los originales, también en carpetas sincronizadas. La consulta diaria opcional contacta con praSoft sin enviar fotografías. Luma verifica la firma del catálogo de versiones y la huella de la descarga antes de ofrecer la sustitución manual.

## Compilación con Xcode instalado
```sh
swift test
mkdir -p /tmp/luma-dist
bash Scripts/dmg.sh /tmp/luma-dist
```
En Xcode utiliza el esquema FotosDeCarpetas. Si añades fuentes ejecuta python3 Scripts/generate_project.py. Cambia la clave pública y la dirección de actualizaciones si distribuyes una variante.

[Documentación](docs/Technical.md) · [Próximos pasos](ROADMAP.md) · [Colaborar](CONTRIBUTING.md) · [Seguridad](SECURITY.md) · [MIT](LICENSE)

Pablo Romero Álvarez · [praSoft](https://prasoft.es/) · [Privacidad y aviso legal](https://prasoft.es/aviso-legal/#luma)
