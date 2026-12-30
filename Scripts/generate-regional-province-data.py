#!/usr/bin/env python3
"""Generate coarse mainland admin-1 adjacency from pinned Natural Earth 5.1.1.

Data only (no host lists, location inputs, or network calls). Python stdlib.
Source/license: https://www.naturalearthdata.com/downloads/10m-cultural-vectors/10m-admin-1-states-provinces/
https://www.naturalearthdata.com/about/terms-of-use/
Official zip SHA256 pinned below. Polygon shared-line adjacency threshold 1 km.
Representative point distances use Natural Earth's latitude/longitude label
coordinates; this is geographical ordering, NOT RTT, POP or transport evidence.
"""
import collections, hashlib, json, math, re, struct, sys, zipfile
from pathlib import Path

EXPECTED = "efc59726337323058f9446210adc96673179cd344e053666ee3d28cb58ba2b05"
BASE = "ne_10m_admin_1_states_provinces"
ZIP_URL = "https://naturalearth.s3.amazonaws.com/10m_cultural/ne_10m_admin_1_states_provinces.zip"
CCB_URL = "https://github.com/Kanda-Akihito-Kun/ccb/blob/main/update.go"
CCB_SHA = "f0052f88c50754b748e6720b6392752f13058f45de1b2bfe270eb79675bd162d"
SUFFIXES = ("维吾尔自治区","維吾爾自治區","壮族自治区","壯族自治區","回族自治区","回族自治區","自治区","自治區","省","市")

def distance(a,b):
    # coordinates (lat,lon)
    lat1,lon1,lat2,lon2=map(math.radians,(*a,*b))
    h=math.sin((lat2-lat1)/2)**2+math.cos(lat1)*math.cos(lat2)*math.sin((lon2-lon1)/2)**2
    return 6371.0088*2*math.asin(min(1,math.sqrt(h)))

def aliases(row):
    labels={row["name_zh"],row["name_zht"]}
    labels.update(row["name_local"].split("|"))
    for label in list(labels):
        for suffix in SUFFIXES:
            if label.endswith(suffix):
                labels.add(label[:-len(suffix)]);break
    return sorted(l for l in labels if l and all("\u3400"<=c<="\u9fff" for c in l))

def read_dbf(buffer):
    n,header,record=struct.unpack_from("<IHH",buffer,4)
    fields={};off=1;i=32
    while buffer[i]!=13:
        descriptor=buffer[i:i+32]
        name=descriptor[:11].split(b"\0",1)[0].decode()
        length=descriptor[16]
        fields[name]=(off,length)
        off+=length;i+=32
    rows={}
    for index in range(n):
        blob=buffer[header+index*record:header+(index+1)*record]
        if blob[0]==42:continue
        def get(field):
            off,length=fields[field]
            return blob[off:off+length].decode("utf8",errors="replace").strip("\0 ")
        if get("adm0_a3")!="CHN":continue
        code=get("iso_3166_2")
        # Exact mainland province-like ISO record; excludes non-province
        # synthetic disputed-island codes such as CN-X01~.
        if not re.fullmatch(r"CN-[A-Z]{2}",code):continue
        row={k:get(k) for k in ("name_zh","name_zht","name_local")}
        rows[index]=(code[3:].lower(),aliases(row),(float(get("latitude")),float(get("longitude"))))
    assert len(rows)==31 and len({v[0] for v in rows.values()})==31
    assert all(v[1] for v in rows.values())
    all_aliases=[x for v in rows.values() for x in set(v[1])]
    assert len(all_aliases)==len(set(all_aliases))
    return rows

def read_shared_edges(buffer,rows):
    edges=collections.defaultdict(set);offset=100;index=0
    while offset<len(buffer):
        number,words=struct.unpack_from(">II",buffer,offset)
        assert number==index+1
        data=buffer[offset+8:offset+8+words*2]
        offset+=8+words*2
        if index in rows:
            code=rows[index][0]
            assert struct.unpack_from("<I",data,0)[0]==5
            num_parts,num_points=struct.unpack_from("<II",data,36)
            starts=list(struct.unpack_from("<"+"I"*num_parts,data,44))+[num_points]
            # Quantize to 1e-5 deg to tolerate tiny serialization differences,
            # while requiring actual matching segments, not point contact.
            points=[tuple(round(v,5) for v in struct.unpack_from("<dd",data,44+4*num_parts+16*i)) for i in range(num_points)]
            for a,b in zip(starts,starts[1:]):
                for p,q in zip(points[a:b-1],points[a+1:b]):
                    if p!=q:edges[tuple(sorted((p,q)))].add(code)
        index+=1
    lengths=collections.defaultdict(float)
    for (p,q),owners in edges.items():
        if len(owners)==2:
            lengths[tuple(sorted(owners))]+=distance((p[1],p[0]),(q[1],q[0]))
    adjacency={v[0]:set() for v in rows.values()}
    for (a,b),length in lengths.items():
        if length>=1:
            adjacency[a].add(b);adjacency[b].add(a)
    return adjacency,lengths

def main():
    archive=Path(sys.argv[1]); assert hashlib.sha256(archive.read_bytes()).hexdigest()==EXPECTED
    with zipfile.ZipFile(archive) as z:
        assert z.read(BASE+".VERSION.txt").strip()==b"5.1.1"
        rows=read_dbf(z.read(BASE+".dbf"))
        adjacency,lengths=read_shared_edges(z.read(BASE+".shp"),rows)
    codes={code:(labels,point) for code,labels,point in rows.values()}
    result={}
    for code,(labels,point) in sorted(codes.items()):
        neighbors=adjacency[code]
        def order(values):return sorted(values,key=lambda c:(distance(point,codes[c][1]),c))
        second=set().union(*(adjacency[n] for n in neighbors))-{code}-neighbors
        # Island with no shared mainland polygon: bounded three nearest
        # representative points, a weaker band than actual land adjacency.
        if not neighbors:
            second=set(order(set(codes)-{code})[:3])
        result[code]={"labels":labels,"adjacent":order(neighbors),"near":order(second)}
    assert all(code not in row["adjacent"]+row["near"] for code,row in result.items())
    assert all(code in result[n]["adjacent"] for code,row in result.items() for n in row["adjacent"])
    # The MIT CCB source is used ONLY for its small regionPatternMap, never
    # its host lists, scanner, IP calls, or URL rewrite logic. Exact tokens;
    # no prefix/substring matching against any URL.
    ccb=Path(sys.argv[2]).read_bytes()
    assert hashlib.sha256(ccb).hexdigest()==CCB_SHA
    table=ccb.decode().split("regionPatternMap = []Region{",1)[1].split("\n\t}",1)[0]
    provider_alias={label:code for code,row in result.items() for label in row["labels"]}
    # CCB uses these abbreviated Chinese province names in its public table.
    # Resolve only those exact factual labels, no broad fuzzy matching.
    short={"黑省":"黑龙江","内蒙":"内蒙古"}
    ccb_alias={}
    for token,name in re.findall(r'Abbr: "([^"]+)", Name: "([^"]+)"',table):
        label=token.strip("-").lower()
        province=provider_alias.get(short.get(name,name))
        if province is not None:
            assert re.fullmatch(r"[a-z0-9]{2,12}",label)
            assert ccb_alias.get(label,province)==province
            ccb_alias[label]=province
    # Exact data-derived ISO province tokens are allowed only for provinces
    # corroborated by CCB's region map and only if the CCB label prefixes
    # cannot refer to another province. E.g. hb/hn/sx stay unknown because
    # actual source tokens with those prefixes resolve to different regions.
    cdn_alias=dict(ccb_alias)
    for code in set(ccb_alias.values()):
        prefix_provinces={p for token,p in ccb_alias.items() if token.startswith(code)}
        if not prefix_provinces or prefix_provinces=={code}:
            assert cdn_alias.get(code,code)==code
            cdn_alias[code]=code
    for ambiguous in ("hb","hn","sx"):
        assert ambiguous not in cdn_alias
    data={"dataVersion":"5.1.1","source":ZIP_URL,"sha256":EXPECTED,"license":"public domain Natural Earth",
          "ccbSource":CCB_URL,"ccbSHA256":CCB_SHA,"ccbLicense":"MIT",
          "provinces":result,"cdnAliases":dict(sorted(cdn_alias.items()))}
    json_text=json.dumps(data,ensure_ascii=False,sort_keys=True,indent=2)+"\n"
    print(json_text,end="")
    if len(sys.argv)>3:
        def swift_strings(values):return "["+",".join(json.dumps(v,ensure_ascii=False) for v in values)+"]"
        lines=["import Foundation","","/// Generated data only; do not edit by hand.",
               "/// Natural Earth 5.1.1 Admin-1, public domain; https://www.naturalearthdata.com/about/terms-of-use/",
               "/// Source archive sha256: "+EXPECTED,
               "/// CCB exact regionPatternMap label evidence, MIT; "+CCB_URL,
               "/// CCB source sha256: "+CCB_SHA,
               "/// Reproduce: Scripts/generate-regional-province-data.py <NE.zip> <ccb-update.go> <output.swift>",
               "/// No POP, host list, device location, IP or physical network prediction.",
               "nonisolated enum RegionalProvinceData {",
               "    struct Province:Sendable { let labels:[String]; let adjacent:[String]; let near:[String] }",
               "    static let provinces:[String:Province] = ["]
        for code,row in result.items():
            lines.append(f'        "{code}":.init(labels:{swift_strings(row["labels"])},adjacent:{swift_strings(row["adjacent"])},near:{swift_strings(row["near"])}),')
        lines.extend(["    ]","    static let cdnAliases:[String:String] = ["])
        for label,code in sorted(cdn_alias.items()):
            lines.append(f'        "{label}":"{code}",')
        lines.extend(["    ]","    static let providerLabels:[String:String] = Dictionary(uniqueKeysWithValues: provinces.flatMap{code,province in province.labels.map{($0,code)}})",
                      "    static func provinceCode(providerLabel:String?)->String? { providerLabel.flatMap{providerLabels[$0]} }",
                      "    static func geographicRank(origin:String?,regionalLabel:String)->Int? {",
                      "        guard let origin,let province=provinces[origin],let destination=cdnAliases[regionalLabel] else{return nil}",
                      "        if origin==destination{return 0}",
                      "        if let index=province.adjacent.firstIndex(of:destination){return 1+index}",
                      "        if let index=province.near.firstIndex(of:destination){return 1+province.adjacent.count+index}",
                      "        return nil","    }","}",""])
        Path(sys.argv[3]).write_text("\n".join(lines))
    print("31 rows, shared line edges",sum(len(v) for v in adjacency.values())//2,
          "Beijing",result["bj"],"CDN aliases",len(cdn_alias),file=sys.stderr)
if __name__=="__main__":main()
