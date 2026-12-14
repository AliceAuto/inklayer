import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/sync/control_client.dart';

void main() {
  group('OpenDocumentRequest', () {
    const doc =
        '957da3512ba0a847b57a7b2f740b202a8659749fe50a31e9044fab4e7f943030';

    test('parses an exact 1-based PDF page', () {
      final request = OpenDocumentRequest.tryParse(<String, Object?>{
        'type': 'open',
        'request_id': 'r1',
        'doc_id': doc,
        'page': 3,
        'source': 'obsidian',
      });
      expect(request, isNotNull);
      expect(request!.docId, doc);
      expect(request.page, 3);
      expect(request.requestId, 'r1');
      expect(request.source, 'obsidian');
    });

    test('rejects malformed documents, pages and rects', () {
      expect(
        OpenDocumentRequest.tryParse(<String, Object?>{
          'type': 'open',
          'doc_id': 'too-short',
          'page': 1,
        }),
        isNull,
      );
      expect(
        OpenDocumentRequest.tryParse(<String, Object?>{
          'type': 'open',
          'doc_id': doc,
          'page': 0,
        }),
        isNull,
      );
      expect(
        OpenDocumentRequest.tryParse(<String, Object?>{
          'type': 'open',
          'doc_id': doc,
          'page': 1,
          'rect': <Object?>[0, 1, double.nan, 2],
        }),
        isNull,
      );
      expect(
        OpenDocumentRequest.tryParse(<String, Object?>{
          'type': 'ping',
          'doc_id': doc,
          'page': 1,
        }),
        isNull,
      );
    });

    test('parses signed cross-device links without exposing a token', () {
      final request = OpenDocumentRequest.tryParseLink(
        'vesselpdf://edit?doc=$doc&page=2&target=android&intent=edit'
        '&server=https%3A%2F%2Fexample.com&exp=123&sig=abc',
      );
      expect(request, isNotNull);
      expect(request!.server, 'https://example.com');
      expect(request.expiresAt, 123);
      expect(request.signature, 'abc');
    });

    test('parses edit links with an explicit cross-device target', () {
      final request = OpenDocumentRequest.tryParseLink(
        'vesselpdf://edit?doc=$doc&page=7&target=android&intent=edit',
      );
      expect(request, isNotNull);
      expect(request!.page, 7);
      expect(request.target, 'android');
      expect(request.intent, 'edit');
    });

    test('accepts a page-relative rect for future focus highlighting', () {
      final request = OpenDocumentRequest.tryParse(<String, Object?>{
        'type': 'open',
        'doc_id': doc,
        'page': 2,
        'rect': <Object?>[10, 20, 100, 80],
      });
      expect(request?.rect, <double>[10, 20, 100, 80]);
    });
    test('parses canonical and legacy native open URIs', () {
      for (final scheme in <String>['vesselpdf', 'inklayer']) {
        final request = OpenDocumentRequest.tryParseLink(
          '$scheme://open?doc=$doc&page=4&source=obsidian',
        );
        expect(request, isNotNull);
        expect(request!.docId, doc);
        expect(request.page, 4);
        expect(request.source, 'obsidian');
      }

      expect(
        OpenDocumentRequest.tryParseLink('https://example.com/open?doc=$doc'),
        isNull,
      );
      expect(
        OpenDocumentRequest.tryParseLink('inklayer://other?doc=$doc&page=1'),
        isNull,
      );
    });
  });
}
