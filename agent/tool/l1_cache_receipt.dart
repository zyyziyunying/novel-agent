part of 'openai_l1.dart';

// This policy applies only to requests validated against the current wire
// contract. A/B omit options on the wire; C explicitly selects its mode.
const _cacheReceiptPolicy = 'implicit-optional-explicit-required-1';
const _absent = {'absent', 'null'};
const _fields = {'mode', 'ttl', 'comparison', 'prewarm'};
const _states = {'absent', 'null', 'invalidType', 'other'};

String _choice(Json obj, String key, Set<String> allowed) {
  if (!obj.containsKey(key)) return 'absent';
  final value = obj[key];
  if (value == null) return 'null';
  if (value is! String) return 'invalidType';
  return allowed.contains(value) ? value : 'other';
}

String _writeDetail(Json details, int? writes) {
  if (!details.containsKey('cache_write_tokens_details')) return 'absent';
  final ttl = details['cache_write_tokens_details'];
  if (ttl == null) return 'null';
  if (ttl is! Json) return 'invalidType';
  final short = ttl['ttl_30m_tokens'], long = ttl['ttl_12h_tokens'];
  if (short is! int || long is! int || short < 0 || long < 0) {
    return 'malformed';
  }
  if (long != 0) return 'longWrite';
  return short == writes ? 'matched' : 'mismatch';
}

// Never retain provider text, comparison IDs or unrecognized values, even
// on a rejected response. All values in this structure are fixed labels.
Json _evidence(Json raw, int? writes) {
  final opt = raw['prompt_cache_options'];
  final details = raw['usage']['input_tokens_details'] as Json;
  return {
    'options': !raw.containsKey('prompt_cache_options')
        ? 'absent'
        : opt == null
        ? 'null'
        : opt is Json
        ? 'object'
        : 'invalidType',
    if (opt is Json) ...{
      'mode': _choice(opt, 'mode', {'implicit', 'explicit'}),
      'ttl': _choice(opt, 'ttl', {'30m', '12h'}),
      'comparison': !opt.containsKey('comparison_response_id')
          ? 'absent'
          : opt['comparison_response_id'] == null
          ? 'null'
          : 'present',
      'prewarm': !opt.containsKey('prewarm')
          ? 'absent'
          : switch (opt['prewarm']) {
              false => 'off',
              true => 'on',
              null => 'null',
              _ => 'invalidType',
            },
    },
    'writeDetails': _writeDetail(details, writes),
  };
}

// Replayed on journal read. Absence of the WHOLE optional object is the
// only exception. A supplied object must be complete and consistent.
String _verdict(Json e, String arm, int? writes) {
  final options = e['options'];
  final implicit = arm == 'A' || arm == 'B';
  final supplied = options == 'object';
  _require(implicit || arm == 'C', 'cacheMode');
  _require(
    {..._absent, 'object', 'invalidType'}.contains(options) &&
        {
          ..._absent,
          'invalidType',
          'malformed',
          'longWrite',
          'matched',
          'mismatch',
        }.contains(e['writeDetails']),
    'cacheMode',
  );
  object(e, {'options', 'writeDetails', if (supplied) ..._fields});
  if (supplied) {
    _require(
      {..._states, 'implicit', 'explicit'}.contains(e['mode']) &&
          {..._states, '30m', '12h'}.contains(e['ttl']) &&
          {..._absent, 'present'}.contains(e['comparison']) &&
          {..._absent, 'on', 'off', 'invalidType'}.contains(e['prewarm']),
      'cacheMode',
    );
    if (e['mode'] != (implicit ? 'implicit' : 'explicit')) {
      return 'modeMismatch';
    }
    if (e['ttl'] != '30m') return 'ttlMismatch';
    if (e['comparison'] == 'present') return 'comparison';
    if (e['prewarm'] != 'absent' && e['prewarm'] != 'off') return 'prewarm';
  } else {
    if (!_absent.contains(options)) return 'malformedOptions';
    if (!implicit) return 'explicitRequired';
  }
  if (writes == null) return 'missingWrites';
  if (!{..._absent, 'matched'}.contains(e['writeDetails'])) return 'cacheTtl';
  return supplied ? 'confirmed' : 'requestDefault';
}

String? _rejection(String verdict) => switch (verdict) {
  'confirmed' || 'requestDefault' => null,
  'missingWrites' || 'cacheTtl' => verdict,
  _ => 'cacheMode',
};

void _cacheReceipt(Json raw, Json receipt, String arm) {
  final int? writes = receipt['usage']['writes'];
  final evidence = _evidence(raw, writes);
  final verdict = _verdict(evidence, arm, writes);
  receipt['cacheEvidence'] = evidence;
  receipt['cacheVerdict'] = verdict;
  final rejection = _rejection(verdict);
  if (rejection != null) throw Denied(rejection);
  if (verdict == 'confirmed') receipt['cacheMode'] = evidence['mode'];
}

void _verifyCacheEvidence(Json row, String arm) {
  final checked = row.containsKey('cacheEvidence');
  if (!checked) {
    _require(
      !row.containsKey('cacheVerdict') &&
          !row.containsKey('cacheMode') &&
          (row['kind'] == 'count' ||
              row['usage'] == null && row['state'] != 'ok' ||
              row['transport']?['phase'] == 'metering' && row['state'] != 'ok'),
      'cacheMode',
    );
    return;
  }
  _require(row['kind'] == 'generate' && row['usage'] != null, 'cacheMode');
  final evidence = row['cacheEvidence'] as Json;
  final verdict = _verdict(evidence, arm, row['usage']['writes']);
  final rejection = _rejection(verdict);
  _require(
    row['cacheVerdict'] == verdict &&
        (verdict == 'confirmed'
            ? row['cacheMode'] == evidence['mode']
            : !row.containsKey('cacheMode')) &&
        (rejection != null
            ? row['state'] == rejection &&
                  row['transport']['phase'] == 'validatingCache'
            : !const {
                'cacheMode',
                'cacheTtl',
                'missingWrites',
              }.contains(row['state'])),
    'cacheMode',
  );
}
