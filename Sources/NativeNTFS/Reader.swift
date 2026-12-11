// SPDX-License-Identifier: GPL-3.0-or-later
// Original MountBridge implementation. No FUSE or NTFS-3G API or source dependency.
import Foundation

enum NTFSReadError: Error, LocalizedError {
    case corrupt(String), unsupported(String), missing, stale, io
    var errorDescription:String? {
        switch self {
        case .corrupt(let why): return "Повреждённая структура NTFS: " + why
        case .unsupported(let why): return "Собственное ядро пока не поддерживает: " + why
        case .missing: return "Файл не найден"
        case .stale: return "Запись NTFS изменилась или ссылка устарела"
        case .io: return "Не удалось полностью прочитать данные NTFS"
        }
    }
}

struct NTFSBytes {
    var data:Data
    var count:Int { data.count }
    func slice(_ offset:Int,_ length:Int)throws->Data {
        guard offset>=0,length>=0,offset<=count,length<=count-offset else {throw NTFSReadError.corrupt("границы поля")}
        let base=data.startIndex
        return data.subdata(in:(base+offset)..<(base+offset+length))
    }
    func number(_ offset:Int,_ length:Int)throws->UInt64 {
        guard (1...8).contains(length) else {throw NTFSReadError.corrupt("размер числа")}
        let bytes=try slice(offset,length)
        return bytes.enumerated().reduce(0){$0 | UInt64($1.element)<<($1.offset*8)}
    }
    func u8(_ p:Int)throws->UInt8 {UInt8(try number(p,1))}
    func u16(_ p:Int)throws->UInt16 {UInt16(try number(p,2))}
    func u32(_ p:Int)throws->UInt32 {UInt32(try number(p,4))}
    func u64(_ p:Int)throws->UInt64 {try number(p,8)}
    func string(_ p:Int,_ units:Int)throws->String {
        let bytes=try slice(p,units*2)
        guard let name=String(data:bytes,encoding:.utf16LittleEndian),!name.contains("\0") else {throw NTFSReadError.unsupported("имя с некорректным UTF-16")}
        return name
    }
}

func ntfsAdd(_ a:UInt64,_ b:UInt64)throws->UInt64 {
    let (v,o)=a.addingReportingOverflow(b);guard !o else {throw NTFSReadError.corrupt("переполнение суммы")};return v
}
func ntfsMultiply(_ a:UInt64,_ b:UInt64)throws->UInt64 {
    let (v,o)=a.multipliedReportingOverflow(by:b);guard !o else {throw NTFSReadError.corrupt("переполнение размера")};return v
}

struct NTFSGeometry {
    let sector:Int,cluster:Int,record:Int,index:Int
    let bytes:UInt64,mft:UInt64,serial:UInt64
    init(_ data:Data,resourceSize:UInt64)throws {
        let b=NTFSBytes(data:data)
        guard try b.slice(3,8)==Data("NTFS    ".utf8),try b.u16(510)==0xaa55 else {throw NTFSReadError.corrupt("сигнатура загрузочного сектора")}
        let sector=Int(try b.u16(11));self.sector=sector;let sectors=Int(try b.u8(13))
        guard [512,1024,2048,4096].contains(sector),sectors>0,sectors<=128,sectors & (sectors-1)==0 else {throw NTFSReadError.unsupported("геометрия секторов/кластеров")}
        cluster=sector*sectors
        func recordSize(_ p:Int)throws->Int {
            let signed=Int(Int8(bitPattern:try b.u8(p)))
            guard signed != 0,signed >= -16 else {throw NTFSReadError.corrupt("размер записи")}
            let value=signed<0 ? 1<<(-signed) : signed*sector*sectors
            guard value>=sector,value<=65536,value % sector==0,value & (value-1)==0 else {throw NTFSReadError.unsupported("размер записи")}
            return value
        }
        record=try recordSize(64);index=try recordSize(68)
        bytes=try ntfsMultiply(b.u64(40),UInt64(sector))
        guard bytes>=UInt64(cluster),bytes<=resourceSize else {throw NTFSReadError.corrupt("том выходит за границы носителя")}
        mft=try ntfsMultiply(b.u64(48),UInt64(cluster));serial=try b.u64(72)
        guard mft<=bytes,UInt64(record)<=bytes-mft else {throw NTFSReadError.corrupt("расположение MFT")}
    }
}

/// Multi-sector transfer fixups must match BEFORE interpreting any attributes.
func ntfsFixup(_ data:Data,magic:String)throws->NTFSBytes {
    // NTFS update-sequence stride is always 512, including 4K-sector media.
    let sector=512
    var b=NTFSBytes(data:data.startIndex==0 ? data : Data(data))
    guard try b.slice(0,4)==Data(magic.utf8),sector>=512,b.count % sector==0 else {throw NTFSReadError.corrupt("заголовок "+magic)}
    let p=Int(try b.u16(4)),n=Int(try b.u16(6))
    guard n==b.count/sector+1,p>=8,p%2==0,p+n*2<=sector-2 else {throw NTFSReadError.corrupt("таблица fixup")}
    let token=try b.slice(p,2)
    for i in 1..<n {
        let end=i*sector-2
        guard try b.slice(end,2)==token else {throw NTFSReadError.corrupt("незавершённая запись сектора")}
        let replacement=try b.slice(p+2*i,2)
        let base=b.data.startIndex
        b.data.replaceSubrange((base+end)..<(base+end+2),with:replacement)
    }
    return b
}

struct NTFSRun {
    let vcn:UInt64,clusters:UInt64,lcn:UInt64?
}
struct NTFSAttribute {
    let type:UInt32,name:String,flags:UInt16
    let resident:Data?,runs:[NTFSRun],size:UInt64,initialized:UInt64
    init(_ b:NTFSBytes,geometry g:NTFSGeometry)throws {
        type=try b.u32(0);flags=try b.u16(12)
        let nonresident=try b.u8(8),nameCount=Int(try b.u8(9)),nameOffset=Int(try b.u16(10))
        guard nonresident<=1 else {throw NTFSReadError.corrupt("форма атрибута")}
        let minimum=nonresident==0 ? 24 : 64
        guard b.count>=minimum,nameCount==0 || nameOffset>=minimum else {throw NTFSReadError.corrupt("имя атрибута")}
        name=try b.string(nameOffset,nameCount)
        if nonresident==0 {
            let n=Int(try b.u32(16)),p=Int(try b.u16(20))
            guard p>=minimum,p>=nameOffset+nameCount*2 else {throw NTFSReadError.corrupt("резидентные данные")}
            resident=try b.slice(p,n);runs=[];size=UInt64(n);initialized=size
        } else {
            resident=nil;size=try b.u64(48);initialized=try b.u64(56)
            guard initialized<=size else {throw NTFSReadError.corrupt("инициализированный размер")}
            guard try b.u64(16)==0 else {throw NTFSReadError.unsupported("продолжение атрибута в другой записи MFT")}
            let high=try b.u64(24);var p=Int(try b.u16(32))
            guard p>=minimum,p>=nameOffset+nameCount*2 else {throw NTFSReadError.corrupt("смещение runlist")}
            var vcn:UInt64=0,lcn:Int64=0,list=[NTFSRun](),terminated=false
            while p<b.count {
                let header=try b.u8(p);p+=1
                if header==0 {terminated=true;break}
                let a=Int(header & 15),z=Int(header>>4)
                guard (1...8).contains(a),z<=8,list.count<8192 else {throw NTFSReadError.corrupt("runlist")}
                let length=try b.number(p,a);p+=a
                guard length>0 else {throw NTFSReadError.corrupt("пустой run")}
                var physical:UInt64?=nil
                if z>0 {
                    var delta=try b.number(p,z)
                    if z<8 && delta & (UInt64(1)<<(z*8-1)) != 0 {delta |= UInt64.max<<(z*8)}
                    let (next,overflow)=lcn.addingReportingOverflow(Int64(bitPattern:delta))
                    guard !overflow,next>=0 else {throw NTFSReadError.corrupt("адрес run")}
                    lcn=next;physical=UInt64(next)
                    let end=try ntfsMultiply(ntfsAdd(UInt64(next),length),UInt64(g.cluster))
                    guard end<=g.bytes else {throw NTFSReadError.corrupt("run за пределами тома")}
                }
                p+=z;list.append(.init(vcn:vcn,clusters:length,lcn:physical));vcn=try ntfsAdd(vcn,length)
            }
            guard terminated,try ntfsMultiply(vcn,UInt64(g.cluster))>=size,
                  (vcn==0 && size==0) || (vcn>0 && high==vcn-1) else {throw NTFSReadError.corrupt("длина runlist")}
            runs=list
        }
    }
    func requireReadable()throws {
        guard flags & 0x4001==0 else {throw NTFSReadError.unsupported("сжатый или зашифрованный поток NTFS")}
    }
}

struct NTFSRecord {
    let id:UInt64,sequence:UInt16,directory:Bool,links:UInt16
    let attributes:[NTFSAttribute]
    init(_ b:NTFSBytes,id:UInt64,geometry:NTFSGeometry)throws {
        self.id=id;sequence=try b.u16(16);links=try b.u16(18)
        let flags=try b.u16(22)
        guard flags & 1 != 0 else {throw NTFSReadError.stale}
        directory=flags & 2 != 0
        guard try b.u64(32)==0 else {throw NTFSReadError.unsupported("добавочная запись MFT")}
        let used=Int(try b.u32(24)),allocated=Int(try b.u32(28));var p=Int(try b.u16(20))
        guard used<=b.count,allocated==b.count,used<=allocated,p>=max(48,Int(try b.u16(4))+Int(try b.u16(6))*2),p%8==0 else {throw NTFSReadError.corrupt("границы записи MFT")}
        var attrs=[NTFSAttribute](),terminated=false
        while p<=used-4 {
            let type=try b.u32(p)
            if type==0xffffffff {terminated=true;break}
            guard p<=used-16 else {throw NTFSReadError.corrupt("заголовок атрибута")}
            let length=Int(try b.u32(p+4))
            guard length>=24,length%8==0,length<=used-p,attrs.count<512 else {throw NTFSReadError.corrupt("длина атрибута")}
            if type==0x20 {throw NTFSReadError.unsupported("ATTRIBUTE_LIST: атрибуты в дополнительных записях MFT")}
            attrs.append(try NTFSAttribute(NTFSBytes(data:b.slice(p,length)),geometry:geometry));p+=length
        }
        guard terminated else {throw NTFSReadError.corrupt("конец атрибутов")}
        attributes=attrs
    }
    func attribute(_ type:UInt32,_ name:String="")throws->NTFSAttribute {
        let found=attributes.filter{$0.type==type && Array($0.name.utf16)==Array(name.utf16)}
        guard found.count==1 else {if found.isEmpty {throw NTFSReadError.missing};throw NTFSReadError.corrupt("дублированный атрибут")}
        return found[0]
    }
    var reference:UInt64 { id | UInt64(sequence)<<48 }
}

struct NTFSEntry:Codable {
    let name:String,reference:UInt64,directory:Bool
}
struct NTFSFileInfo:Codable {
    let reference:UInt64,directory:Bool,size:UInt64,links:UInt16
}

/// All I/O is read-only by construction: this engine has no write callback.
/// A reader belongs to one serialized owner; mutable media are not cached.
final class NTFSReader {
    let geometry:NTFSGeometry
    private let io:(UInt64,Int)throws->Data
    private let mft:NTFSAttribute
    private var upcase:[UInt16]=[]
    private(set) var label="NTFS",dirty=false
    let maximumRead=4*1024*1024
    init(size:UInt64,read:@escaping (UInt64,Int)throws->Data)throws {
        io=read
        let boot=try read(0,512);guard boot.count==512 else {throw NTFSReadError.io}
        geometry=try NTFSGeometry(boot,resourceSize:size)
        let bytes=try read(geometry.mft,geometry.record);guard bytes.count==geometry.record else {throw NTFSReadError.io}
        let record=try NTFSRecord(ntfsFixup(bytes,magic:"FILE"),id:0,geometry:geometry)
        mft=try record.attribute(0x80);try mft.requireReadable()
        guard mft.resident==nil,mft.initialized==mft.size,mft.runs.allSatisfy({$0.lcn != nil}) else {throw NTFSReadError.corrupt("MFT data")}
        let volume=try self.record(3),info=try volume.attribute(0x70)
        let v=NTFSBytes(data:try stream(info,offset:0,length:12))
        guard try v.u8(8)==3,try v.u8(9)<=1 else {throw NTFSReadError.unsupported("версия NTFS")}
        dirty=try v.u16(10) & 1 != 0
        if let name=volume.attributes.first(where:{$0.type==0x60}) {
            guard let data=name.resident,data.count<=512,data.count%2==0 else {throw NTFSReadError.corrupt("имя тома")}
            label=try NTFSBytes(data:data).string(0,data.count/2)
        }
        let table=try self.record(10).attribute(0x80)
        guard table.size==131072 else {throw NTFSReadError.corrupt("таблица $UpCase")}
        let t=NTFSBytes(data:try stream(table,offset:0,length:131072))
        upcase=try (0..<65536).map{try t.u16($0*2)}
        guard try self.record(5).directory else {throw NTFSReadError.corrupt("корневой каталог")}
    }
    private func physical(_ offset:UInt64,_ length:Int)throws->Data {
        guard length>=0,length<=maximumRead,offset<=geometry.bytes,UInt64(length)<=geometry.bytes-offset else {throw NTFSReadError.corrupt("границы чтения")}
        let data=try io(offset,length);guard data.count==length else {throw NTFSReadError.io};return data
    }
    func stream(_ attr:NTFSAttribute,offset:UInt64,length:Int)throws->Data {
        try attr.requireReadable()
        guard length>=0,length<=maximumRead else {throw NTFSReadError.unsupported("слишком большой запрос чтения")}
        guard offset<attr.size,length>0 else {return Data()}
        let count=Int(min(UInt64(length),attr.size-offset))
        if let resident=attr.resident {let base=resident.startIndex;return resident.subdata(in:(base+Int(offset))..<(base+Int(offset)+count))}
        var result=Data(),position=offset
        while result.count<count {
            let amount=count-result.count
            if position>=attr.initialized {result.append(Data(count:amount));break}
            let cluster=UInt64(geometry.cluster),vcn=position/cluster
            guard let run=attr.runs.first(where:{vcn >= $0.vcn && vcn-$0.vcn<$0.clusters}) else {throw NTFSReadError.corrupt("пропуск в runlist")}
            let within=position % cluster,remaining=try ntfsMultiply(run.clusters-(vcn-run.vcn),cluster)-within
            let n=Int(min(UInt64(amount),remaining,attr.initialized-position))
            guard n>0 else {throw NTFSReadError.corrupt("пустой диапазон чтения")}
            if let lcn=run.lcn {
                let address=try ntfsAdd(ntfsMultiply(ntfsAdd(lcn,vcn-run.vcn),cluster),within)
                result.append(try physical(address,n))
            } else {result.append(Data(count:n))}
            position+=UInt64(n)
        }
        return result
    }
    func record(_ reference:UInt64)throws->NTFSRecord {
        let id=reference & 0x0000ffffffffffff,sequence=UInt16(reference>>48)
        let offset=try ntfsMultiply(id,UInt64(geometry.record))
        guard offset<=mft.size,UInt64(geometry.record)<=mft.size-offset else {throw NTFSReadError.stale}
        let bytes=try stream(mft,offset:offset,length:geometry.record)
        let r=try NTFSRecord(ntfsFixup(bytes,magic:"FILE"),id:id,geometry:geometry)
        guard sequence==0 || r.sequence==sequence else {throw NTFSReadError.stale}
        return r
    }
    func info(_ reference:UInt64)throws->NTFSFileInfo {
        let r=try record(reference)
        // Reparse points must never be silently exposed as ordinary files.
        guard !r.attributes.contains(where:{$0.type==0xc0}) else {throw NTFSReadError.unsupported("reparse point / ссылка")}
        let size=r.directory ? 0 : try r.attribute(0x80).size
        return .init(reference:r.reference,directory:r.directory,size:size,links:r.links)
    }
    func readFile(_ reference:UInt64,offset:UInt64,length:Int)throws->Data {
        let info=try info(reference)
        guard !info.directory else {throw NTFSReadError.unsupported("чтение каталога как файла")}
        return try stream(record(info.reference).attribute(0x80),offset:offset,length:length)
    }
    func entries(_ reference:UInt64)throws->[NTFSEntry] {
        let r=try record(reference);guard r.directory else {throw NTFSReadError.unsupported("объект не является каталогом")}
        let root=r.attributes.filter{$0.type==0x90 && $0.name=="$I30"}
        guard root.count==1,let rootData=root[0].resident else {throw NTFSReadError.corrupt("INDEX_ROOT")}
        let b=NTFSBytes(data:rootData)
        guard try b.u32(0)==0x30,try b.u32(4)==1,try Int(b.u32(8))==geometry.index else {throw NTFSReadError.unsupported("тип индекса каталога")}
        var result=[NTFSEntry](),visited=Set<UInt64>()
        func walk(_ b:NTFSBytes,_ header:Int,_ depth:Int)throws {
            guard depth<=32 else {throw NTFSReadError.corrupt("глубина дерева каталога")}
            let first=Int(try b.u32(header)),used=Int(try b.u32(header+4)),allocated=Int(try b.u32(header+8))
            guard first>=16,first%8==0,used>=first,used<=allocated,allocated<=b.count-header else {throw NTFSReadError.corrupt("границы индекса")}
            var p=header+first;let end=header+used;var terminal=false
            while p<=end-16 {
                let length=Int(try b.u16(p+8)),keyLength=Int(try b.u16(p+10)),flags=try b.u16(p+12)
                guard length>=16,length%8==0,length<=end-p,flags & ~3==0,keyLength<=length-16-(flags & 1==1 ? 8 : 0) else {throw NTFSReadError.corrupt("запись индекса")}
                if flags & 1==1 {
                    let vcn=try b.u64(p+length-8)
                    guard visited.count<16384,visited.insert(vcn).inserted else {throw NTFSReadError.corrupt("цикл индекса / лимит 16384 блоков")}
                    let unit=UInt64(geometry.cluster<=geometry.index ? geometry.cluster : geometry.sector)
                    let offset=try ntfsMultiply(vcn,unit)
                    guard offset % UInt64(geometry.index)==0 else {throw NTFSReadError.corrupt("выравнивание INDX")}
                    let bitmap=try r.attribute(0xb0,"$I30"),index=offset/UInt64(geometry.index)
                    let bit=try stream(bitmap,offset:index/8,length:1)
                    guard bit.count==1,bit[bit.startIndex] & (1<<UInt8(index%8)) != 0 else {throw NTFSReadError.stale}
                    let bytes=try stream(r.attribute(0xa0,"$I30"),offset:offset,length:geometry.index)
                    guard bytes.count==geometry.index else {throw NTFSReadError.corrupt("короткий INDX")}
                    let child=try ntfsFixup(bytes,magic:"INDX")
                    guard try child.u64(16)==vcn else {throw NTFSReadError.stale}
                    try walk(child,24,depth+1)
                }
                if flags & 2==2 {guard keyLength==0 else {throw NTFSReadError.corrupt("конечная запись индекса")};terminal=true;break}
                guard keyLength>=66 else {throw NTFSReadError.corrupt("ключ FILE_NAME")}
                let key=NTFSBytes(data:try b.slice(p+16,keyLength)),nameCount=Int(try key.u8(64)),namespace=try key.u8(65)
                guard namespace<=3,66+nameCount*2<=keyLength,nameCount>0 else {throw NTFSReadError.corrupt("имя в индексе")}
                let parent=try key.u64(0)
                guard parent==r.reference else {throw NTFSReadError.stale}
                let name=try key.string(66,nameCount)
                guard !name.contains("/"),!name.contains("\\"),name != ".." else {throw NTFSReadError.unsupported("небезопасное имя")}
                if namespace != 2 && name != "." {
                    guard result.count<250000 else {throw NTFSReadError.unsupported("каталог более 250000 имён")}
                    let reference=try b.u64(p)
                    guard reference>>48 != 0 else {throw NTFSReadError.stale}
                    result.append(.init(name:name,reference:reference,directory:try key.u32(56) & 0x10000000 != 0))
                }
                p+=length
            }
            guard terminal else {throw NTFSReadError.corrupt("незавершённый индекс")}
        }
        try walk(b,16,0)
        guard Set(result.map{Array($0.name.utf16)}).count==result.count else {throw NTFSReadError.corrupt("повторяющееся имя")}
        return result
    }
    func folded(_ name:String)->[UInt16] {name.utf16.map{upcase[Int($0)]}}
    func lookup(_ directory:UInt64,name:String)throws->UInt64 {
        guard !name.isEmpty,name != ".",name != "..",!name.contains("/"),!name.contains("\\"),!name.contains("\0") else {throw NTFSReadError.unsupported("компонент пути")}
        let list=try entries(directory)
        if let exact=list.first(where:{Array($0.name.utf16)==Array(name.utf16)}) { _=try record(exact.reference);return exact.reference }
        let key=folded(name)
        let matches=list.filter{folded($0.name)==key}
        guard matches.count<=1 else {throw NTFSReadError.unsupported("неоднозначное имя с разным регистром")}
        guard let match=matches.first else {throw NTFSReadError.missing}
        _=try record(match.reference);return match.reference
    }
    func resolve(_ path:String)throws->UInt64 {
        guard path.hasPrefix("/"),!path.contains("\0") else {throw NTFSReadError.unsupported("нужен абсолютный путь внутри NTFS")}
        var reference=try record(5).reference
        for part in path.split(separator:"/") {reference=try lookup(reference,name:String(part))}
        return reference
    }
}
