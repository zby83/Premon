use Premon::App;

my $app = Premon::App.new;

$app.get('/', -> $req, %params {
    q:to/HTML/;
    <!doctype html>
    <html>
      <head><meta charset="utf-8"><title>Premon</title></head>
      <body>
        <h1>Premon dev server</h1>
        <p>Try <a href="/api/hello/raku">/api/hello/raku</a></p>
      </body>
    </html>
    HTML
});

$app.get('/api/hello/:name', -> $req, %params {
    %(
        message => "Hello, %params<name>!",
        path    => $req.path,
        query   => %($req.query),
    );
});

$app.post('/echo', -> $req, %params {
    %(
        body         => $req.body,
        content_type => $req.header('content-type'),
    );
});

$app;
