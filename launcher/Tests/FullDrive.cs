using System;
using System.IO;

namespace Tiny11Options.Launcher.Tests;

/// A log file on a full drive: everything that reaches the drive fails.
internal sealed class FullDrive : MemoryStream
{
    /// A file keeps what it could not write, so closing it fails once more.
    public Stream Open() => new BufferedStream(this);

    public bool Closed { get; private set; }

    public override void Write(byte[] buffer, int offset, int count) => throw new IOException("There is not enough space on the disk.");
    public override void Write(ReadOnlySpan<byte> buffer) => throw new IOException("There is not enough space on the disk.");

    protected override void Dispose(bool disposing)
    {
        Closed = true;
        base.Dispose(disposing);
    }
}
