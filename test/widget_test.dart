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

  testWidgets('measurement dashboard shows pH, conductivity, and temperature',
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

    expect(find.text('pH'), findsWidgets);
    expect(find.text('EC mS/cm'), findsOneWidget);
    expect(find.text('Temp °C'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    ble.dispose();
  });
}
