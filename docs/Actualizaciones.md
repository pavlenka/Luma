# Conservación del catálogo entre versiones

La edición 1.10.1 incorpora dos puntos de recuperación SQLite. El actualizador guarda una instantánea del catálogo, incluidos los cambios WAL, antes de entregar el DMG. En el primer inicio de cada compilación con una base existente, se guarda otra antes de abrir o migrar el catálogo. Las copias se comprueban con quick_check antes de publicarse. Si la copia falla se detiene la operación. Las copias quedan dentro de Application Support/FotosDeCarpetas/Backups en el contenedor. Contienen rutas privadas y permisos guardados, no originales. No las subas al repositorio.

Si macOS invalida el acceso, conecta el volumen y usa «Restablecer acceso…» sobre la ruta que ya figura en la biblioteca. Elige exactamente la misma carpeta. El registro conserva su identificador. No elimines la carpeta del catálogo para volver a añadirla. Un cambio de identidad puede requerir autorización adicional incluso para el contenedor. Una copia de SQLite no sustituye ese permiso.

## Publicación

Las compilaciones locales sin identidad siguen siendo ad hoc. No las instales encima de una edición que uses a diario. El flujo de publicación usa LUMA_RELEASE=1, LUMA_SIGN_IDENTITY (huella de 40 caracteres), LUMA_PREVIOUS_APP (copia del bundle anterior fuera de iCloud) y opcionalmente LUMA_KEYCHAIN. Conserva la misma identidad y una copia cifrada de la clave privada fuera de Git. La clave Ed25519 del catálogo de versiones es independiente.

La primera transición desde ad hoc se bloquea salvo que se haya preparado la recuperación y se declare LUMA_FIRST_STABLE_MIGRATION=1. Explica a los usuarios que pueden tener que renovar el acceso esa vez. Las siguientes versiones deben satisfacer el requisito de firma anterior, mantener el identificador, incrementar el número de compilación y conservar el sandbox.

Ejecuta bash Scripts/check-upgrade.sh con la identidad elegida. Autoriza solo la carpeta Photos temporal que imprime el script. Se usan un identificador de laboratorio nuevo, una imagen de muestra y dos procesos separados con el modelo y el catálogo de Luma. No se abre la biblioteca personal. El empaquetado de publicación incluye esta prueba. Si falla, no publiques. Antes de distribuir, prueba también el DMG descargado en otro Mac. Una firma autofirmada no equivale a Developer ID ni a notarización.
