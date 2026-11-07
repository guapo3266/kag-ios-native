*start
[bg storage="room.png" time=200]
[chara_show name="hero" left=50 top=0 time=200]
[layermode graphic="demo/effect/evening_ovlay.png" mode="overlay" time=200 wait=false]
[if eval exp="sf.config.bgm>=1"]
[tx_img tx1="Demo Engine Ready" x=880 y=120 s=30]
[endif]
こんにちは、[name]。[p_]
*menu
[button name="b1" target="*input_test" graphic="demo/btn_next.png" enterimg="demo/btn_next_.png" x=900 y=300]
[button_ex name="b1" tip="demo/tip_box.png" tip_pos="static" tip_x=900 tip_y=240 cond="mp.pos=='static']
[s]
*input_test
[cm]
[edit name="f.player.name" left=900 top=649 width=420 height=42]
[button target="*after_input" graphic="demo/btn_next.png" enterimg="demo/btn_next_.png" x=1340 y=648]
[s]
*after_input
[commit][cm]
[free_layermode time=100]
[jump/ st="demo/scene2" tg="*extra"]
