// Clicking anywhere on a showcase plot (while not full screen) triggers the card's own full-screen enter button.
$(document).on('click', '.bslib-card[data-full-screen="false"] .js-plotly-plot', function () {
    var enterBtn = $(this).closest('.bslib-card').find('.bslib-full-screen-enter')[0];
    if (enterBtn) enterBtn.click();
});

// On entering full screen, the card resizes instantly but the plot's full-screen chrome (title, margins, tick
// labels) only arrives after the Shiny round-trip rebuilds it. Hiding the plot until Plotly's own redraw completes
// masks the moment where the old small-view chrome would otherwise be seen stretched into the new, larger card. A
// fixed delay isn't reliable here - the round-trip + redraw takes noticeably longer and less predictably on mobile
// than desktop - so this waits for Plotly's actual "afterplot" event instead, with a timeout fallback in case that
// event never fires.
// bslib dispatches "bslib.card" as a native custom event with a literal dot in its type - jQuery's .on() would parse
// that dot as a namespace separator instead of matching it, so this uses addEventListener with manual delegation
// instead.
document.addEventListener('bslib.card', function (e) {
    if (!e.detail.fullScreen) return;

    var card = e.target.closest('.bslib-card');
    if (!card) return;

    var plotDiv = card.querySelector('.js-plotly-plot');
    if (!plotDiv) return;

    $(plotDiv).css('opacity', 0);

    var revealed = false;
    var reveal = function () {
        if (revealed) return;
        revealed = true;
        $(plotDiv).animate({ opacity: 1 }, 150);
    };

    plotDiv.once('plotly_afterplot', reveal);
    setTimeout(reveal, 800);
});

// Reports the browser's viewport width to Shiny as input$window_width, so showcase plot font sizes (see
// resolve_axis_font_size() in R/metrics_helpers.R) can scale up on wider screens. Shiny's built-in
// session$clientData output width/height reporting is specific to plotOutput()/imageOutput() and doesn't cover
// plotlyOutput() - confirmed by this never actually updating in production - so this reports window.innerWidth
// directly instead. Resize handling is debounced to avoid a reactive update (and plot re-render) on every pixel
// during a live window drag.
function sendWindowWidth() {
    Shiny.setInputValue('window_width', window.innerWidth);
}
$(document).on('shiny:connected', sendWindowWidth);

var windowWidthResizeTimeout;
$(window).on('resize', function () {
    clearTimeout(windowWidthResizeTimeout);
    windowWidthResizeTimeout = setTimeout(sendWindowWidth, 250);
});
