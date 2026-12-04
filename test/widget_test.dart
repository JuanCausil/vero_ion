import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vero_ion_final/main.dart';

void main() {
  testWidgets('Vero Ion app starts on login screen', (tester) async {
    await tester.pumpWidget(const VeroIonApp());
    await tester.pump();

    expect(find.text('VERO ION'), findsOneWidget);
    expect(find.text('Email productor'), findsOneWidget);
    expect(find.text('Contraseña'), findsOneWidget);
  });

  testWidgets('measurement dashboard hides pH and shows conductivity and temp',
      (tester) async {
    final ble = BleController();
    await tester.pumpWidget(MaterialApp(
      home: VeroDashboard(
        pond: const {
          'id': 1,
          'nombre': 'Estanque 1',
          'pez': 'Tilapia Roja',
          'cantidad': 10
        },
        user: const {'id': 1},
        ble: ble,
      ),
    ));
    await tester.pump();

    expect(find.text('pH'), findsNothing);
    expect(find.text('EC mS/cm'), findsOneWidget);
    expect(find.text('Temp °C'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    ble.dispose();
  });

  testWidgets('long Bluetooth status does not overflow a phone-sized app bar',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final ble = BleController()
      ..estado =
          'Error: FlutterBluePlusException | connect | device disconnected';
    await tester.pumpWidget(MaterialApp(
      home: VeroDashboard(
        pond: const {
          'id': 1,
          'nombre': 'Estanque 1',
          'pez': 'Tilapia Roja',
          'cantidad': 10
        },
        user: const {'id': 1},
        ble: ble,
      ),
    ));
    await tester.pump();

    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    ble.dispose();
  });

  testWidgets('measurement and options interfaces do not expose pH',
      (tester) async {
    final ble = BleController()..estado = 'Conectado';
    await tester.pumpWidget(MaterialApp(
      home: VeroDashboard(
        pond: const {
          'id': 1,
          'nombre': 'Estanque 1',
          'pez': 'Tilapia Roja',
          'cantidad': 10
        },
        user: const {'id': 1},
        ble: ble,
      ),
    ));
    await tester.pump();

    await tester.tap(find.text('Medir'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pH'), findsNothing);
    expect(find.textContaining('Medir EC'), findsOneWidget);

    await tester.tap(find.text('Volver'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Estadísticas y opciones'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pH'), findsNothing);
    expect(find.text('Conductividad EC (mS/cm)'), findsOneWidget);

    await tester.tap(find.text('Calibración'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pH'), findsNothing);
    expect(find.text('Iniciar Calibración de EC'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    ble.dispose();
  });
}
