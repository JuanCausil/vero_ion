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
- Mediciones de conductividad y temperatura desde la interfaz.
- La lectura y el almacenamiento interno de pH se conservan; sus controles están deshabilitados.
- Indicadores segun rangos saludables por especie.
- Historial, graficos y reportes.
- Calibracion guiada de la sonda de conductividad.
- Exportacion e importacion de respaldos JSON.
- Autenticacion y almacenamiento en Supabase con acceso por usuario (RLS).
- Migracion de cuentas, estanques e historial desde la base SQLite del dispositivo.

## Requisitos

- Flutter compatible con Dart SDK 3.6.
- Android con Bluetooth y ubicacion habilitados.
- Proyecto Supabase configurado con la migracion SQL incluida.

## Configuracion de Supabase

1. En el panel del proyecto Supabase, abre **SQL Editor** y ejecuta el contenido de
   [`supabase/migrations/20261204123000_initial_schema.sql`](supabase/migrations/20261204123000_initial_schema.sql).
2. Para no pedir verificacion de correo, abre **Authentication > Providers >
   Email** y desactiva **Confirm email**. Este ajuste requiere acceso al panel
   del proyecto; la clave publicable de la app no puede cambiarlo.
3. La URL y la clave publicable del proyecto estan configuradas en
   [`lib/supabase_config.dart`](lib/supabase_config.dart). La clave publicable es
   para clientes; no agregues una clave `service_role` a la app.
4. Instala y ejecuta la app con los comandos siguientes.

Al iniciar sesion por primera vez con una cuenta SQLite existente, la app valida
la contrasena local y crea la cuenta en Supabase Auth. Cuando la sesion de nube
queda activa, migra estanques e historial de forma idempotente y elimina los
registros locales de esa cuenta. Las contrasenas no se copian a las tablas de la
app: solo se envian a Supabase Auth. Los respaldos exportan los datos del usuario
autenticado y no incluyen contrasenas. Si la contraseña local tiene menos de 6
caracteres, la app pide crear una nueva contraseña compatible con Supabase Auth.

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
