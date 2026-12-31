import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import Ajv from 'ajv';
import type { AnySchema } from 'ajv';
import {
  parseManifestEdit,
  parseManifestEditResult,
  parseManifestExport,
} from '../typescript/manifest';

function json(relativePath: string): unknown {
  return JSON.parse(readFileSync(new URL(relativePath, import.meta.url), 'utf8'));
}

function assertSchema(schemaPath: string, value: unknown): void {
  const validate = new Ajv({ strict: false }).compile(json(schemaPath) as AnySchema);
  assert.equal(validate(value), true, JSON.stringify(validate.errors));
}

test('manifest export fixture satisfies schema and Valibot', () => {
  const fixture = json('./fixtures/manifest/v1/full.json');
  assertSchema('../schema/manifest-v1.json', fixture);
  const manifest = parseManifestExport(fixture);
  assert.equal(manifest.contract, 'moonstone:manifest:v1');
  assert.equal(manifest.manifest.scripts[0]?.command, 'zig fmt --check . && zig build "$@"');
  assert.throws(() => parseManifestExport({ ...manifest, unexpected: true }));
  assert.equal(manifest.manifest.project.moonstone, '>=0.11');
  // Moonstone 0.11.7 and earlier do not export the field.
  const { moonstone: _omitted, ...olderProject } = manifest.manifest.project;
  const older = parseManifestExport({ ...manifest, manifest: { ...manifest.manifest, project: olderProject } });
  assert.equal(older.manifest.project.moonstone, undefined);
});

test('manifest edit fixtures satisfy schemas and Valibot', () => {
  const editFixture = json('./fixtures/manifest-edit/v1/migrate.json');
  assertSchema('../schema/manifest-edit-v1.json', editFixture);
  const edit = parseManifestEdit(editFixture);
  assert.equal(edit.operations.length, 2);
  const add = { ...edit, operations: [{
    kind: 'add_dependency', dependency: { name: 'moonstone/ballad', constraint: '^0.5.2', role: 'tool' },
  }] };
  assertSchema('../schema/manifest-edit-v1.json', add);
  assert.equal(parseManifestEdit(add).operations[0]?.kind, 'add_dependency');
  const retired = { ...edit, operations: [{ kind: 'set_script', name: 'build', command: 'zig build' }] };
  assert.throws(() => parseManifestEdit(retired));
  assert.throws(() => assertSchema('../schema/manifest-edit-v1.json', retired));
  assert.throws(() => parseManifestEdit({ ...edit, expected_revision: 'not-a-revision' }));

  const resultFixture = json('./fixtures/manifest-edit-result/v1/applied.json');
  assertSchema('../schema/manifest-edit-result-v1.json', resultFixture);
  assert.equal(parseManifestEditResult(resultFixture).applied, 2);
});
