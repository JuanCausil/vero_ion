# VERO ION

Aplicacion movil Flutter para monitorear calidad de agua en unidades de produccion
acuicola. El sistema recibe datos del prototipo VERO ION por Bluetooth LE.

## Variables compatibles

- pH: rango documentado del sensor entre 0 y 14.
- Conductividad electrica: rango documentado entre 1 y 15 mS/cm.
- Temperatura: lectura del sensor DS18b20.

## Comunicacion con el dispositivo

La aplicacion utiliza los siguientes comandos definidos en el firmware:

- `SETPH`: activa el modo pH.
- `SETEC`: activa el modo de conductividad electrica.
- `V`: solicita el valor de la variable activa.
- `T`: solicita la temperatura.
- `MODE`: consulta el modo activo.
- `enterph`, `calph`, `exitph`: calibracion de pH.
- `enterec`, `calec`, `exitec`: calibracion de conductividad.

## Funcionalidades

- Registro e ingreso de productores.
- Registro de estanques y especies.
- Conexion con el dispositivo mediante BLE.
- Reconexion automatica.
- Mediciones de pH, conductividad y temperatura.
- Indicadores segun rangos saludables por especie.
- Historial, graficos y reportes.
- Calibracion guiada de sondas.
- Exportacion e importacion de respaldos JSON.

## Requisitos

- Flutter compatible con Dart SDK 3.6.
- Android con Bluetooth y ubicacion habilitados.

## Ejecucion

```bash
flutter pub get
flutter run
```

## Validacion

```bash
flutter analyze
flutter test
flutter build apk
```
