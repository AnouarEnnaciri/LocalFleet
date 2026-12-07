# Default VM specification. Any value can be overridden on the command line,
# e.g.  .\localfleet.ps1 create -Name lf-db-01 -MemoryMB 3072
@{
    Name     = 'lf-web-01'
    Cpus     = 2
    MemoryMB = 1536
    DiskGB   = 20
    IsoPath  = 'C:\ISO\ubuntu-24.04.5-live-server-amd64.iso'
}
