use FireFly::App;

my $app = App.new;

$app.add('GET', '/', -> $ctx {
    $ctx.html(q:to/HTML/);
    <!doctype html>
    <html>
      <head><meta charset="utf-8"><title>Premon + FireFly</title></head>
      <body>
        <h1>Premon + FireFly dev server</h1>
        <p>Try <a href="/api/hello/raku?who=premon">/api/hello/raku?who=premon</a></p>
      </body>
    </html>
    HTML
});

$app.add('GET', '/api/hello/{name:alpha}', -> $ctx {
    $ctx.json({
        message => "Hello, {$ctx.params<name>}!",
        who     => ($ctx.query-param('who') || 'world'),
    });
});

$app.add('POST', '/echo', -> $ctx {
    $ctx.text('echo:' ~ $ctx.body-text);
});

$app.add('GET', '/cookie', -> $ctx {
    $ctx.set-cookie('premon_demo', '1');
    $ctx.text('cookie set');
});

$app;
