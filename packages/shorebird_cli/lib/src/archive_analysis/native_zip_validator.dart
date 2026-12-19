import 'package:archive/archive_io.dart';

/// Validates ZIP records before their bytes are used for native comparisons.
class NativeZipValidator {
  /// Creates a validator for diagnostic messages for [platform].
  const NativeZipValidator(this.platform);

  /// Platform name used in validation errors.
  final String platform;

  /// Reads every central directory entry without coalescing duplicate names.
  ZipDirectory readDirectory(InputFileStream input) {
    final directory = ZipDirectory()..read(input);
    if (directory.filePosition < 0 ||
        directory.numberOfThisDisk != 0 ||
        directory.diskWithTheStartOfTheCentralDirectory != 0 ||
        directory.fileHeaders.length !=
            directory.totalCentralDirectoryEntries ||
        directory.totalCentralDirectoryEntriesOnThisDisk !=
            directory.totalCentralDirectoryEntries) {
      throw FormatException('Invalid $platform ZIP directory');
    }
    return directory;
  }

  /// Rejects unreadable, encrypted, inconsistent, or unsupported file records.
  /// Returns the byte offset immediately after the validated record.
  int validateEntry(
    InputFileStream input,
    ZipDirectory directory,
    ZipFileHeader header, {
    bool allowSymbolicLinks = false,
  }) {
    Never invalid() => throw FormatException(
      'Invalid or unsupported $platform ZIP entry',
      header.filename,
    );

    if (header.localHeaderOffset < 0 ||
        header.localHeaderOffset + 30 > directory.centralDirectoryOffset ||
        header.diskNumberStart != 0 ||
        (!allowSymbolicLinks &&
            (header.externalFileAttributes >> 16) & 0xf000 == 0xa000) ||
        (header.generalPurposeBitFlag & 0x41) != 0 ||
        !{0, 8}.contains(header.compressionMethod)) {
      invalid();
    }
    final local = input.subset(position: header.localHeaderOffset);
    if (local.readUint32() != ZipFile.zipSignature) invalid();
    local.readUint16(); // Version needed to extract.
    final flags = local.readUint16();
    final compression = local.readUint16();
    local.readUint32(); // Modification time and date.
    final crc = local.readUint32();
    var compressedSize = local.readUint32();
    var uncompressedSize = local.readUint32();
    final nameLength = local.readUint16();
    final extraLength = local.readUint16();
    final dataOffset = header.localHeaderOffset + 30 + nameLength + extraLength;
    if (dataOffset + header.compressedSize > directory.centralDirectoryOffset ||
        flags != header.generalPurposeBitFlag ||
        compression != header.compressionMethod ||
        local.readString(size: nameLength) != header.filename) {
      invalid();
    }
    final extra = local.readBytes(extraLength);
    var zip64 = false;
    while (extra.length >= 4) {
      final id = extra.readUint16();
      final length = extra.readUint16();
      if (length > extra.length) invalid();
      final field = extra.readBytes(length);
      if (id != 1) continue;
      zip64 = true;
      if (uncompressedSize == 0xffffffff) {
        if (field.length < 8) invalid();
        uncompressedSize = field.readUint64();
      }
      if (compressedSize == 0xffffffff) {
        if (field.length < 8) invalid();
        compressedSize = field.readUint64();
      }
      break;
    }
    if (!zip64 &&
        (compressedSize == 0xffffffff || uncompressedSize == 0xffffffff)) {
      invalid();
    }
    var recordEnd = dataOffset + header.compressedSize;
    final hasDescriptor = flags & 8 != 0;
    if (hasDescriptor) {
      // ZipFile takes sizes from the central directory, so inspect the
      // descriptor itself before accepting either copy.
      int? descriptorEnd({required bool signed}) {
        final end = recordEnd + (signed ? 8 : 4) + (zip64 ? 16 : 8);
        if (end > directory.centralDirectoryOffset) return null;
        final descriptor = input.subset(position: recordEnd);
        if (signed && descriptor.readUint32() != 0x08074b50) return null;
        if (descriptor.readUint32() != header.crc32) return null;
        int readSize() =>
            zip64 ? descriptor.readUint64() : descriptor.readUint32();
        return readSize() == header.compressedSize &&
                readSize() == header.uncompressedSize
            ? end
            : null;
      }

      final end = descriptorEnd(signed: false) ?? descriptorEnd(signed: true);
      if (end == null) invalid();
      recordEnd = end;
      if ((crc != 0 && crc != header.crc32) ||
          (compressedSize != 0 && compressedSize != header.compressedSize) ||
          (uncompressedSize != 0 &&
              uncompressedSize != header.uncompressedSize)) {
        invalid();
      }
    } else if (crc != header.crc32 ||
        compressedSize != header.compressedSize ||
        uncompressedSize != header.uncompressedSize) {
      invalid();
    }
    final file = header.file;
    if (file == null ||
        file.filename != header.filename ||
        file.crc32 != header.crc32 ||
        file.compressedSize != header.compressedSize ||
        file.uncompressedSize != header.uncompressedSize ||
        file.getStream(decompress: false).length != header.compressedSize) {
      invalid();
    }
    return recordEnd;
  }
}
