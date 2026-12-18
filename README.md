# Guía técnica de Luma

Luma es un visor de fotografías para Mac con chip de Apple y macOS 14 o posterior. Trabaja sobre carpetas elegidas por el usuario. La interfaz está en español.

## Biblioteca y permisos

Añade una carpeta con ⌘O. Luma guarda una referencia de acceso de macOS para volver a abrirla. Si desconectas un disco, vuelve a conectarlo antes de actualizar la biblioteca. Si macOS vuelve a pedir permiso, abre el menú contextual de la carpeta, elige **Restablecer acceso…** y selecciona la misma ubicación.

El catálogo SQLite guarda el índice de archivos, la relación con las carpetas vigiladas y las exclusiones. Las miniaturas se guardan en la caché. Los originales permanecen en sus carpetas. Enviar una imagen a la Papelera afecta al archivo original y puede sincronizarse con iCloud.

## Arquitectura

- **Sources/App** contiene la interfaz SwiftUI, los controles de AppKit y la coordinación del acceso a archivos.
- **Sources/PhotoCore** gestiona el catálogo, la exploración de carpetas, los eventos de FSEvents y las importaciones desde tarjetas SD.
- **Sources/CSQLite** permite a las pruebas de Swift Package Manager usar la biblioteca SQLite del sistema.

## Compilación y pruebas

Abre el proyecto en Xcode y selecciona el esquema FotosDeCarpetas. Para ejecutar las pruebas de PhotoCore desde la raíz del repositorio, usa `swift test`. Para probar el visor, utiliza una carpeta temporal con copias de imágenes y una cuenta de prueba. Comprueba los permisos, el acceso tras reiniciar y la recuperación al reconectar el volumen.

Si vas a comunicar una incidencia, incluye la versión de macOS, la versión de Luma y los pasos para reproducirla. Omite las rutas personales, las fotos privadas y los archivos del catálogo.
