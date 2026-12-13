import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/models/doc.dart';

void main() {
  test('DocSummary 解析服务端字段并拆分路径', () {
    final doc = DocSummary.fromJson({
      'doc_id': 'abc123',
      'path': r'D:\Docs\Papers\paper.pdf',
      'byte_size': 2048,
      'page_count': 12,
      'epoch': 2,
      'ink_rev': 7,
      'status': 'live',
      'last_seen_at': 1700000000000,
    });

    expect(doc.docId, 'abc123');
    expect(doc.fileName, 'paper.pdf');
    expect(doc.parentPath, 'D:/Docs/Papers');
    expect(doc.pageCount, 12);
    expect(doc.byteSize, 2048);
    expect(doc.epoch, 2);
    expect(doc.inkRev, 7);
    expect(doc.statusLabel, '可用');
    expect(doc.isHealthy, isTrue);
  });

  test('DocSummary 处理缺失字段与异常状态', () {
    final doc = DocSummary.fromJson({
      'doc_id': 'x',
      'path': 'paper.pdf',
      'status': 'quarantined',
    });

    expect(doc.parentPath, '');
    expect(doc.pageCount, 0);
    expect(doc.statusLabel, '已隔离');
    expect(doc.isHealthy, isFalse);
  });

  test('DocManifest 解析页面几何信息', () {
    final manifest = DocManifest.fromJson({
      'doc_id': 'doc-1',
      'path': '/docs/a.pdf',
      'page_count': 1,
      'pages': [
        {
          'index': 1,
          'width': 595.0,
          'height': 842.0,
          'display_width': 842.0,
          'display_height': 595.0,
          'cropbox': [0, 0, 595.5, 842.5],
          'rotation': 90,
          'object_id': '3,0',
        },
      ],
      'page_box_sig': 'sig',
      'content_hash': 'hash',
      'epoch': 1,
      'ink_rev': 4,
      'pdf_size': 999,
      'status': 'live',
    });

    expect(manifest.pageCount, 1);
    expect(manifest.pages, hasLength(1));
    final page = manifest.pages.single;
    expect(page.index, 1);
    expect(page.displayWidth, 842.0);
    expect(page.displayHeight, 595.0);
    expect(page.cropbox, [0.0, 0.0, 595.5, 842.5]);
    expect(page.rotation, 90);
    expect(page.objectId, '3,0');
    expect(manifest.pageBoxSig, 'sig');
    expect(manifest.pdfSize, 999);
  });

  test('DocManifest 在缺少 page_count 时回退到 pages 长度', () {
    final manifest = DocManifest.fromJson({
      'doc_id': 'doc-2',
      'path': '/docs/b.pdf',
      'pages': [
        {'index': 1},
        {'index': 2},
      ],
    });

    expect(manifest.pageCount, 2);
    expect(manifest.pages, hasLength(2));
  });

  test('ScanReport 生成中文摘要', () {
    final report = ScanReport.fromJson({
      'added': 2,
      'updated': 1,
      'skipped': 3,
      'errors': ['a.pdf: bad'],
    });

    expect(report.total, 6);
    expect(report.summary, contains('新增 2'));
    expect(report.summary, contains('1 个文件出错'));
  });
}
