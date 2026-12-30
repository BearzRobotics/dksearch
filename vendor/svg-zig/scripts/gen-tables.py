import sys,re,html,os
from html.parser import HTMLParser
class Rows(HTMLParser):
    """The cells of every table row of a page, as text."""
    def __init__(s): super().__init__(); s.rows=[]; s.row=None; s.cell=None
    def handle_starttag(s,t,a):
        if t=='tr': s.row=[]
        if t in('td','th') and s.row is not None: s.cell=''
    def handle_endtag(s,t):
        if t in('td','th') and s.cell is not None: s.row.append(' '.join(s.cell.split())); s.cell=None
        if t=='tr' and s.row is not None: s.rows.append(s.row); s.row=None
    def handle_data(s,d):
        if s.cell is not None: s.cell+=d
def rows(f):
    p=Rows(); p.feed(open(f,encoding='utf-8').read()); return p.rows
# Usage: gen-tables.py DIR > src/tables.zig, where DIR holds the six index pages saved as SVG11-eltindex.html,
# SVG11-attindex.html, SVG11-propidx.html and the same for SVG2.
R=sys.argv[1]
def elements(f):
    t=open(f,encoding='utf-8').read()
    return sorted({re.sub(r'<[^>]+>','',m).strip('‘’ ') for m in re.findall(r'class="element-name">(.*?</a>)',t,re.S)})
e11=elements(R+'/SVG11-eltindex.html'); e2=elements(R+'/SVG2-eltindex.html')
clean=lambda s:[x.strip(' ‘’\'') for x in s.split(',') if x.strip(' ‘’\'')]
allel=sorted(set(e11)|set(e2))
attrs={}
for f,flag in (('SVG11-attindex.html',1),('SVG2-attindex.html',2)):
    for r in rows(R+'/'+f):
        if len(r)<2 or r[0]=='Attribute': continue
        for name in clean(r[0]):
            els=[x for x in clean(r[1]) if x in allel]
            a=attrs.setdefault(name,[set(),0]); a[0]|=set(els); a[1]|=flag
props={}
for f,flag in (('SVG11-propidx.html',1),('SVG2-propidx.html',2)):
    for r in rows(R+'/'+f):
        if len(r)<5 or r[0]=='Name': continue
        name=r[0].strip(' ‘’\'')
        if name.startswith('marker-end'): continue
        ini=r[2].strip(' ‘’'); inh=r[4].strip().lower().startswith('yes')
        props.setdefault(name,[ini,inh,0]); props[name][2]|=flag
# Properties the two indexes leave to other specifications, or list together in one row.
for name,ini,inh in (('marker-start','none',True),('marker-mid','none',True),('marker-end','none',True),
        ('isolation','auto',False),('mix-blend-mode','normal',False),  # CSS Compositing and Blending 1
        ('mask-type','luminance',False),                               # CSS Masking 1
        ('transform','none',False),('transform-origin','0 0',False),   # CSS Transforms 1
        ('white-space','normal',True),('line-height','normal',True),   # CSS Text 3, CSS Inline 3
        ('text-overflow','clip',False),('inline-size','auto',False),('shape-inside','none',False),
        ('shape-subtract','none',False),('shape-padding','0',False),('shape-margin','0',False),  # SVG 2 text, CSS Shapes
        ('text-align','start',True),('text-indent','0',True),('text-orientation','mixed',True)):  # CSS Text, Writing Modes
    props.setdefault(name,[ini,inh,2])
KEYWORDS={'switch','var','use_','error','test','fn','if','else','for','while','const','struct','enum','union','type','and','or','align','inline','linksection','return','try','break','continue','defer','orelse','catch','opaque','packed','async','await'}
def zid(n): return '@"%s"'%n if not re.fullmatch(r'[a-zA-Z_][a-zA-Z0-9_]*',n) or n in KEYWORDS else n
o=['// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception',
'//! Generated from the element, attribute and property indexes of SVG 1.1 (Second Edition) and SVG 2',
'//! (https://www.w3.org/TR/SVG11/, https://www.w3.org/TR/SVG2/) by scripts/gen-tables.py. Do not edit.','',
'const std = @import("std");','','/// Every element either version defines.','pub const Tag = enum {']
o+=['    %s,'%zid(e) for e in allel]
o+=['','    pub fn fromName(name: []const u8) ?Tag {','        return std.meta.stringToEnum(Tag, name);','    }','','    pub fn inSvg11(self: Tag) bool {','        return switch (self) {']
o+=['            %s,'%', '.join('.'+zid(e) for e in e11)]; o[-1]='            '+', '.join('.'+zid(e) for e in e11)+' => true,'
o+=['            else => false,','        };','    }','','    pub fn inSvg2(self: Tag) bool {','        return switch (self) {','            '+', '.join('.'+zid(e) for e in e2)+' => true,','            else => false,','        };','    }','};','',
'pub const Attribute = struct { name: []const u8, svg11: bool, svg2: bool, on: []const Tag };','','/// Attributes as the indexes list them, sorted by name.','pub const attributes = [_]Attribute{']
for n in sorted(attrs):
    els,fl=attrs[n]
    o.append('    .{ .name = "%s", .svg11 = %s, .svg2 = %s, .on = &.{ %s } },'%(n,str(bool(fl&1)).lower(),str(bool(fl&2)).lower(),', '.join('.'+zid(e) for e in sorted(els))))
o+=['};','','pub const Property = struct { name: []const u8, initial: []const u8, inherited: bool };','','/// Style properties, each also a presentation attribute, sorted by name.','pub const properties = [_]Property{']
for n in sorted(props):
    ini,inh,fl=props[n]
    o.append('    .{ .name = "%s", .initial = "%s", .inherited = %s },'%(n,ini.replace('\\','\\\\').replace('"','\\"'),str(inh).lower()))
o+=['};']
print('\n'.join(o))
