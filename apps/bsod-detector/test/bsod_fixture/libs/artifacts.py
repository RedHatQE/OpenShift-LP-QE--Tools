'''
Synthetic evidence artifacts for the offline suite.

Every builder returns bytes shaped only as far as the code under test inspects them (signatures, headers, chunk CRCs,
ELF program headers); nothing is taken from a real guest, dump or cluster. ArtifactFactory writes them into a
per-test evidence directory under pytest's temporary path, one at a time or as the representative run
(REPRESENTATIVE_RUN_FILES).
'''
import gzip
import io
import json
import struct
import tarfile
import zlib
from pathlib import Path, PurePosixPath

import pytest

PAGEDU64_HEADER_SIZE = 0x2000


def PngChunk(kind: bytes, payload: bytes) -> bytes:
    '''One PNG chunk: length, type, payload and its real CRC.'''
    crc = zlib.crc32(kind + payload) & 0xFFFFFFFF
    return struct.pack('>I', len(payload)) + kind + payload + struct.pack('>I', crc)


def PngScanlines(width: int, height: int, bytesPerPixel: int = 3) -> bytes:
    '''Uncompressed image data of a non-interlaced 8-bit PNG: per row, filter type 0 and `width` zero pixels.'''
    return (b'\x00' + bytes(bytesPerPixel * max(width, 1))) * max(height, 1)


def PngBytes(width: int = 1, height: int = 1, isCrcCorrupt: bool = False, *, header: tuple[int, ...] = (8, 2, 0, 0, 0),
             imageData: bytes | None = None, idatParts: int = 1, beforeIdat: bytes = b'', betweenIdat: bytes = b'') -> bytes:
    '''
    A minimal PNG: signature, IHDR (`header`: bit depth, colour type, compression, filter and interlace method; 8-bit
    RGB by default), IDAT and IEND, with real chunk CRCs unless `isCrcCorrupt` (on IHDR). `imageData` is the IDAT data
    as written (by default the compressed PngScanlines of an 8-bit RGB image, one filter byte per row), split into
    `idatParts` IDAT chunks; `beforeIdat` and `betweenIdat` are chunks inserted before the first and after the first
    IDAT chunk.
    '''
    ihdr = PngChunk(b'IHDR', struct.pack('>II5B', width, height, *header))
    if isCrcCorrupt:
        ihdr = ihdr[:-1] + bytes([ihdr[-1] ^ 0xFF])
    data = zlib.compress(PngScanlines(width, height)) if imageData is None else imageData
    size = -(-len(data) // idatParts) if data else 0
    parts = [data[index:index + size] for index in range(0, len(data), size)] if size else [b'']
    idat = [PngChunk(b'IDAT', part) for part in parts]
    return (b'\x89PNG\r\n\x1a\n' + ihdr + beforeIdat + idat[0] + betweenIdat + b''.join(idat[1:]) +
            PngChunk(b'IEND', b''))


def Pagedu64Bytes(*, size: int = PAGEDU64_HEADER_SIZE, signature: bytes = b'PAGEDU64') -> bytes:
    '''A Windows kernel dump header as far as ValidateDump reads it: the signature, zero-padded to `size` bytes.'''
    return (signature + bytes(size))[:size]


def ElfCoreBytes(elfType: int = 4, programCount: int = 1, trailing: bytes = b'') -> bytes:
    '''
    A 64-bit little-endian ELF core (ET_CORE unless `elfType` says otherwise) with one 8-byte PT_NOTE segment.
    `programCount` is the program header count the header claims (only one is present); `trailing` is appended.
    '''
    header = bytearray(64)
    header[:7] = b'\x7fELF\x02\x01\x01'
    struct.pack_into('<HHI', header, 0x10, elfType, 0x3E, 1)
    struct.pack_into('<Q', header, 0x20, 64)
    struct.pack_into('<HHH', header, 0x34, 64, 56, programCount)
    programHeader = bytearray(56)
    struct.pack_into('<I', programHeader, 0, 4)
    struct.pack_into('<Q', programHeader, 8, 120)
    struct.pack_into('<Q', programHeader, 32, 8)
    return bytes(header + programHeader) + b'NOTEDATA' + trailing


def MemoryTargzBytes(members=('vm.memory.dump',), payload: bytes | None = None) -> bytes:
    '''A gzip tar like a KubeVirt memory export: each named member holds `payload` (an ELF core by default).'''
    content = ElfCoreBytes() if payload is None else payload
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode='w:gz') as tar:
        for name in members:
            info = tarfile.TarInfo(name)
            info.size = len(content)
            info.mtime = 0
            tar.addfile(info, io.BytesIO(content))
    return stream.getvalue()


# Member paths of the offline extraction archive, as extract--guest-os--crash-info.sh lays them out.
EXTRACTION_MEMORY = 'MEMORY.DMP'
EXTRACTION_SYSTEM_EVTX = 'Windows/System32/winevt/Logs/System.evtx'
EXTRACTION_APPLICATION_EVTX = 'Windows/System32/winevt/Logs/Application.evtx'


def ExtractionFiles() -> dict[str, bytes]:
    '''The extraction archive's files: the Windows dump copy as small inert PAGEDU64 header bytes, both EVTX logs.'''
    return {EXTRACTION_MEMORY: Pagedu64Bytes(), EXTRACTION_SYSTEM_EVTX: EvtxBytes(),
            EXTRACTION_APPLICATION_EVTX: EvtxBytes()}


def ExtractionArchiveBytes(files: dict[str, bytes] | None = None, *, prefix: str = './',
                           links: tuple[str, ...] = (), extra: tuple[tuple[str, bytes | None], ...] = ()) -> bytes:
    '''
    A gzip tar laid out like the offline extraction archive, which the extractor writes with `tar zc -C <dir> ./`:
    the `prefix` root and each parent directory as directory members ahead of the files under them. `files` maps
    member paths (under `prefix`) to content, by default ExtractionFiles(); each name in `links` is added as a
    symlink, then each (name, content) of `extra` as given, without the prefix (a directory for None). Built in
    memory; nothing is written or extracted.
    '''
    if files is None:
        files = ExtractionFiles()
    buffer = io.BytesIO()
    directories: set[str] = set()
    with tarfile.open(fileobj=buffer, mode='w:gz') as archive:
        def AddDirectory(name: str) -> None:
            if name not in directories:
                directories.add(name)
                info = tarfile.TarInfo(name)
                (info.type, info.mode) = (tarfile.DIRTYPE, 0o755)
                archive.addfile(info)

        if prefix:
            AddDirectory(prefix)
        for (name, data) in files.items():
            for parent in reversed(PurePosixPath(name).parents[:-1]):
                AddDirectory(f'{prefix}{parent}/')
            info = tarfile.TarInfo(prefix + name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
        for name in links:
            info = tarfile.TarInfo(prefix + name)
            (info.type, info.linkname) = (tarfile.SYMTYPE, 'target')
            archive.addfile(info)
        for (name, data) in extra:
            info = tarfile.TarInfo(name)
            if data is None:
                (info.type, info.mode) = (tarfile.DIRTYPE, 0o755)
                archive.addfile(info)
            else:
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


def RecompressedTar(archive: bytes, keep: int | None = None, after: bytes = b'') -> bytes:
    '''
    The gzip tar `archive` decompressed and compressed again as a complete gzip stream: with `keep`, only that many
    bytes after the last member are kept (of the end-of-archive zero blocks and padding), followed by `after`.
    '''
    raw = gzip.decompress(archive)
    if keep is not None:
        with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
            tar.getmembers()
            end = tar.offset
        raw = raw[:end + keep] + after
    return gzip.compress(raw)


def EvtxBytes(size: int = 4096) -> bytes:
    '''An EVTX file header: the ElfFile magic followed by zeros up to `size`.'''
    return (b'ElfFile\x00' + bytes(size))[:size]


# The representative passive run directory, a fixture contract: these 12 top-level regular files, named and placed as
#   their producers write them into the run directory (<evidence mount>/<run ID>), plus `evidence-summary.json`, which
#   the watcher's summary writer adds. Producers: bsod-runner.sh (pre-bsod-domain.xml, vmi-spec.json and the
#   watcher-ready path it passes as --ready-file), preflight-rhov.sh (recovery-metadata.json), bsod-watcher.sh (its
#   pipeline log watcher.log, stage-errors.jsonl, the captured evidence and the readiness marker) and
#   extract--guest-os--crash-info.sh (the archive). It is not a claim that every real run writes each of them, or
#   nothing else.
REPRESENTATIVE_RUN_FILES = (
    'bsod-screenshot.png', 'domain-bsod.xml', 'guest-fs--crash-info--sda3.tgz', 'host-signals.json',
    'launcher-compute.log', 'pre-bsod-domain.xml', 'recovery-metadata.json', 'stage-errors.jsonl', 'vmi-spec.json',
    'vm-memory.elf.tar.gz', 'watcher.log', 'watcher-ready',
)


def RepresentativeRunFiles(runId: str) -> dict[str, bytes | str]:
    '''Synthetic content for REPRESENTATIVE_RUN_FILES: inert headers, small JSON and log text, no real guest data.'''
    domainXml = "<domain type='kvm'><name>fixture-ns_fixture-vm</name></domain>\n"
    return {
        'bsod-screenshot.png': PngBytes(),
        'domain-bsod.xml': domainXml,
        'guest-fs--crash-info--sda3.tgz': ExtractionArchiveBytes(),
        'host-signals.json': json.dumps({'split-lock-trap': {'count': 0}, 'kvm-internal-error': {'count': 0},
                                         'risk': 'low'}) + '\n',
        'launcher-compute.log': '{"level":"info","msg":"synthetic launcher log line"}\n',
        'pre-bsod-domain.xml': domainXml,
        'recovery-metadata.json': json.dumps({'runId': runId}) + '\n',
        # Created empty when the watcher starts; a successful run records no stage error.
        'stage-errors.jsonl': '',
        'vmi-spec.json': json.dumps({'kind': 'VirtualMachineInstance',
                                     'metadata': {'name': 'fixture-vm', 'namespace': 'fixture-ns'}}) + '\n',
        'vm-memory.elf.tar.gz': MemoryTargzBytes(),
        # The watcher's pipeline log: `[HH:MM:SS] message` lines (its Log function).
        'watcher.log': '[00:00:00] watcher armed\n[00:00:01] evidence captured\n[00:00:02] evidence summary written\n',
        # The readiness marker: the run ID and a newline, as the watcher publishes it at the --ready-file path.
        'watcher-ready': f'{runId}\n',
    }


class ArtifactFactory:
    '''Writes synthetic artifacts into one evidence directory and returns their paths.'''

    def __init__(self, root: Path) -> None:
        self.root = root

    def Write(self, name: str, data: bytes | str) -> Path:
        '''Write `data` to `name` (relative to the evidence directory, parents created) and return the path.'''
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(data, str):
            path.write_text(data, encoding='utf-8')
        else:
            path.write_bytes(data)
        return path

    def Screenshot(self, name: str = 'bsod-screenshot.png', **options) -> Path:
        return self.Write(name, PngBytes(**options))

    def Dump(self, name: str = 'MEMORY.DMP', **options) -> Path:
        return self.Write(name, Pagedu64Bytes(**options))

    def MemoryElf(self, name: str = 'vm-memory.elf', **options) -> Path:
        return self.Write(name, ElfCoreBytes(**options))

    def MemoryTargz(self, name: str = 'vm-memory.elf.tar.gz', **options) -> Path:
        return self.Write(name, MemoryTargzBytes(**options))

    def Evtx(self, name: str = 'System.evtx', **options) -> Path:
        return self.Write(name, EvtxBytes(**options))

    def RepresentativeRun(self) -> Path:
        '''
        Write the representative passive run into the evidence directory, whose name is the run ID, and return it:
        the 12 top-level files of REPRESENTATIVE_RUN_FILES. The watcher's evidence summary (`evidence-summary.json`,
        written by `reliability.py write-summary`) completes the 13-entry fixture contract.
        '''
        runId = self.root.name
        for (name, data) in RepresentativeRunFiles(runId).items():
            self.Write(name, data)
        return self.root


@pytest.fixture
def fxtEvidenceDir(tmp_path) -> Path:
    '''An empty run directory, like <evidence mount>/<run ID>, under the test's temporary path.'''
    path = tmp_path / 'evidence' / 'fixture-run-001'
    path.mkdir(parents=True)
    return path


@pytest.fixture
def fxtArtifacts(fxtEvidenceDir) -> ArtifactFactory:
    '''ArtifactFactory writing into fxtEvidenceDir.'''
    return ArtifactFactory(fxtEvidenceDir)
