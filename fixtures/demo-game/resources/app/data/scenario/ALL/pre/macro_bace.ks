[macro name="p_"][p][cm][endmacro]
[macro name="lr_"][l][r][endmacro]
[macro name="_"][font shadow="0x000000"][chara_ptext name=''][endmacro]
[macro name="name"][emb exp="f.player.name"][endmacro]
[macro name="jump/"]
[iscript]
if(!mp.st){mp.str=f.ks;} else {mp.str=mp.st+'.ks'; f.ks=mp.str;}
[endscript]
[jump storage=%str target=%tg]
[endmacro]
[macro name="tx_img"]
[iscript]
mp.scale = (+TG.stat.default_font.size / 27);
mp.sz = (mp.s || 27) * mp.scale;
[endscript]
[ptext layer=1 text=%tx1 size=%sz x=%x y=%y color=0xffffff]
[endmacro]
[iscript]
f.player = { name: 'Viajero' };
sf.config = { bgm: 3, se: 3, text_sp: 4, auto_sp: 4 };
[endscript]
[chara_new name="hero" storage="demo/base.png"]
[chara_layer name="hero" part="eyes" id="def" storage="demo/eyes.png" zindex=10]
[chara_layer name="hero" part="mouth" id="def" storage="demo/mouth.png" zindex=15]
[chara_layer name="hero" part="coat" id="def" storage="demo/coat.png" zindex=20]
[return]
