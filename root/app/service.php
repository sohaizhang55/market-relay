<?php

// 应用服务注册：App::load() 在加载完 config/*.php 后逐个 register()
return [
    // 必须在最前：本机配置缺 key 时，其余服务拿到的都是 null 配置
    \app\lib\ConfigGuard::class,
];
