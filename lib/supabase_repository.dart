import 'package:supabase_flutter/supabase_flutter.dart';

class SupabaseRepository {
  static SupabaseClient get _client => Supabase.instance.client;

  static Iterable<List<T>> _chunks<T>(List<T> values, {int size = 250}) sync* {
    for (var start = 0; start < values.length; start += size) {
      final end = (start + size).clamp(0, values.length);
      yield values.sublist(start, end);
    }
  }

  static Future<List<Map<String, dynamic>>> _getAllPonds(
    String userId,
  ) async {
    const pageSize = 1000;
    final ponds = <Map<String, dynamic>>[];
    for (var start = 0;; start += pageSize) {
      final page = await _client
          .from('ponds')
          .select()
          .eq('owner_id', userId)
          .order('created_at')
          .order('id')
          .range(start, start + pageSize - 1);
      ponds.addAll(page);
      if (page.length < pageSize) return ponds;
    }
  }

  static Future<List<Map<String, dynamic>>> _getAllMeasurements(
    String pondId,
  ) async {
    const pageSize = 1000;
    final measurements = <Map<String, dynamic>>[];
    for (var start = 0;; start += pageSize) {
      final page = await _client
          .from('measurements')
          .select()
          .eq('pond_id', pondId)
          .order('measured_at')
          .order('id')
          .range(start, start + pageSize - 1);
      measurements.addAll(page);
      if (page.length < pageSize) return measurements;
    }
  }

  static Future<Map<String, dynamic>> getProfile(String userId) async {
    final row =
        await _client.from('profiles').select().eq('id', userId).maybeSingle();
    if (row == null) {
      throw StateError('No se encontró el perfil de Supabase para el usuario.');
    }
    return Map<String, dynamic>.from(row);
  }

  static Future<List<Map<String, dynamic>>> getPonds(String userId) async {
    final rows = await _getAllPonds(userId);
    return rows
        .map((row) => {
              'id': row['id'],
              'userId': row['owner_id'],
              'nombre': row['name'],
              'pez': row['species'],
              'cantidad': row['fish_count'],
              'createdAt': row['created_at'],
              'import_key': row['import_key'],
            })
        .toList();
  }

  static Future<Map<String, dynamic>> insertPond(
    String userId,
    Map<String, dynamic> pond,
  ) async {
    final row = await _client
        .from('ponds')
        .insert({
          'owner_id': userId,
          'name': pond['nombre'],
          'species': pond['pez'],
          'fish_count': pond['cantidad'],
        })
        .select()
        .single();
    return {
      'id': row['id'],
      'userId': row['owner_id'],
      'nombre': row['name'],
      'pez': row['species'],
      'cantidad': row['fish_count'],
      'createdAt': row['created_at'],
      'import_key': row['import_key'],
    };
  }

  static Future<int> deletePondAndMeasurements(
    String pondId,
    String userId,
  ) async {
    final rows = await _client
        .from('ponds')
        .delete()
        .eq('id', pondId)
        .eq('owner_id', userId)
        .select('id');
    return rows.length;
  }

  static Future<List<Map<String, dynamic>>> getMeds(String pondId) async {
    final rows = await _client
        .from('measurements')
        .select()
        .eq('pond_id', pondId)
        .order('measured_at', ascending: false)
        .limit(50);
    return rows
        .map((row) => {
              'id': row['id'],
              'pondId': row['pond_id'],
              'ph': row['ph'],
              'ec': row['ec'],
              'temp': row['temperature'],
              'modo': row['mode'],
              'fecha': row['measured_at'],
            })
        .toList();
  }

  static Future<void> insertMed(Map<String, dynamic> measurement) async {
    await _client.from('measurements').insert({
      'pond_id': measurement['pondId'],
      'ph': measurement['ph'],
      'ec': measurement['ec'],
      'temperature': measurement['temp'],
      'mode': measurement['modo'],
      'measured_at': measurement['fecha'],
    });
  }

  static Future<void> migrateLegacyData({
    required String userId,
    required List<Map<String, dynamic>> ponds,
    required List<Map<String, dynamic>> measurements,
  }) async {
    final pondIdMap = <String, String>{};
    final pondRows = ponds
        .map((pond) => {
              'owner_id': userId,
              'name': pond['nombre'],
              'species': pond['pez'],
              'fish_count': pond['cantidad'],
              'created_at': pond['createdAt'],
              'import_key': 'pond:${pond['id']}',
            }..removeWhere((_, value) => value == null))
        .toList();

    for (final pondChunk in _chunks(pondRows)) {
      final savedPonds = await _client
          .from('ponds')
          .upsert(pondChunk, onConflict: 'owner_id,import_key')
          .select('id, import_key');
      for (final pond in savedPonds) {
        pondIdMap[pond['import_key'] as String] = pond['id'] as String;
      }
    }

    final measurementRows = <Map<String, dynamic>>[];
    for (final measurement in measurements) {
      final pondKey = 'pond:${measurement['pondId']}';
      final remotePondId = pondIdMap[pondKey];
      if (remotePondId == null) {
        throw StateError(
          'No se encontró el estanque local ${measurement['pondId']} '
          'al migrar sus mediciones.',
        );
      }
      measurementRows.add({
        'pond_id': remotePondId,
        'ph': measurement['ph'],
        'ec': measurement['ec'],
        'temperature': measurement['temp'],
        'mode': measurement['modo'],
        'measured_at': measurement['fecha'],
        'import_key': 'measurement:${measurement['id']}',
      }..removeWhere((_, value) => value == null));
    }

    for (final measurementChunk in _chunks(measurementRows)) {
      await _client
          .from('measurements')
          .upsert(measurementChunk, onConflict: 'pond_id,import_key');
    }
  }

  static Future<void> markLegacyDataImported(String userId) async {
    await _client.from('profiles').update({
      'legacy_imported_at': DateTime.now().toUtc().toIso8601String()
    }).eq('id', userId);
  }

  static Future<Map<String, dynamic>> exportAllData(
    String userId,
    Map<String, dynamic> profile,
  ) async {
    final ponds = await _getAllPonds(userId);
    final measurements = <Map<String, dynamic>>[];
    for (final pond in ponds) {
      final rows = await _getAllMeasurements(pond['id'] as String);
      for (final row in rows) {
        measurements.add({
          'id': row['id'],
          'pondId': row['pond_id'],
          'ph': row['ph'],
          'ec': row['ec'],
          'temp': row['temperature'],
          'modo': row['mode'],
          'fecha': row['measured_at'],
          'import_key': row['import_key'],
        });
      }
    }

    return {
      'version': 3,
      'exportedAt': DateTime.now().toIso8601String(),
      'app': 'VERO ION · UNAD ECBTI',
      'users': [
        {
          'nombre': profile['full_name'],
          'email': profile['email'],
          'finca': profile['farm_name'],
        }
      ],
      'ponds': ponds
          .map((row) => {
                'id': row['id'],
                'nombre': row['name'],
                'pez': row['species'],
                'cantidad': row['fish_count'],
                'createdAt': row['created_at'],
                'import_key': row['import_key'],
              })
          .toList(),
      'meds': measurements,
    };
  }

  static Future<CloudImportResult> importData(
    Map<String, dynamic> json,
    String userId,
  ) async {
    final ponds = (json['ponds'] as List? ?? [])
        .map((row) => Map<String, dynamic>.from(row as Map))
        .toList();
    final measurements = (json['meds'] as List? ?? [])
        .map((row) => Map<String, dynamic>.from(row as Map))
        .toList();
    final pondRows = <Map<String, dynamic>>[];
    final sourceIdsByImportKey = <String, String>{};
    for (var index = 0; index < ponds.length; index++) {
      final pond = ponds[index];
      final sourceId = pond['id']?.toString();
      final importKey = pond['import_key']?.toString() ??
          (sourceId == null ? 'restore-pond:$index' : 'pond:$sourceId');
      final values = <String, dynamic>{
        'owner_id': userId,
        'name': pond['nombre'],
        'species': pond['pez'],
        'fish_count': pond['cantidad'],
        'created_at': pond['createdAt'],
        'import_key': importKey,
      }..removeWhere((_, value) => value == null);
      pondRows.add(values);
      if (sourceId != null) sourceIdsByImportKey[importKey] = sourceId;
    }

    final pondIdMap = <String, String>{};
    for (final pondChunk in _chunks(pondRows)) {
      final savedPonds = await _client
          .from('ponds')
          .upsert(pondChunk, onConflict: 'owner_id,import_key')
          .select('id, import_key');
      for (final pond in savedPonds) {
        final sourceId = sourceIdsByImportKey[pond['import_key']];
        if (sourceId != null) pondIdMap[sourceId] = pond['id'] as String;
      }
    }

    final measurementRows = <Map<String, dynamic>>[];
    for (var index = 0; index < measurements.length; index++) {
      final measurement = measurements[index];
      final sourcePondId = measurement['pondId']?.toString();
      final remotePondId =
          sourcePondId == null ? null : pondIdMap[sourcePondId];
      if (remotePondId == null) {
        throw const FormatException(
          'La medición hace referencia a un estanque que no está en el backup.',
        );
      }
      final sourceId = measurement['id']?.toString();
      final importKey = measurement['import_key']?.toString() ??
          (sourceId == null
              ? 'restore-measurement:$index'
              : 'measurement:$sourceId');
      final values = <String, dynamic>{
        'pond_id': remotePondId,
        'ph': measurement['ph'],
        'ec': measurement['ec'],
        'temperature': measurement['temp'],
        'mode': measurement['modo'],
        'measured_at': measurement['fecha'],
        'import_key': importKey,
      }..removeWhere((_, value) => value == null);
      measurementRows.add(values);
    }

    for (final measurementChunk in _chunks(measurementRows)) {
      await _client
          .from('measurements')
          .upsert(measurementChunk, onConflict: 'pond_id,import_key');
    }

    return CloudImportResult(ponds.length, measurements.length);
  }
}

class CloudImportResult {
  final int ponds;
  final int meds;

  const CloudImportResult(this.ponds, this.meds);
}
