(() => {
  'use strict';

  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => [...r.querySelectorAll(s)];
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const icon = name => `<svg class="ic"><use href="#i-${name}"/></svg>`;

  // Nav: frosted once the page scrolls.
  const nav = $('.nav');
  const onScroll = () => nav.classList.toggle('scrolled', scrollY > 10);
  addEventListener('scroll', onScroll, { passive: true });
  onScroll();

  // Reveal on scroll, and pause animations in areas that are off screen.
  if ('IntersectionObserver' in window) {
    const reveal = new IntersectionObserver(entries => {
      for (const e of entries) if (e.isIntersecting) { e.target.classList.add('in'); reveal.unobserve(e.target); }
    }, { rootMargin: '0px 0px -8% 0px' });
    $$('[data-reveal]').forEach(el => reveal.observe(el));

    const seen = new IntersectionObserver(entries => {
      for (const e of entries) e.target.classList.toggle('offscreen', !e.isIntersecting);
    });
    $$('[data-animate]').forEach(el => seen.observe(el));
  } else {
    $$('[data-reveal]').forEach(el => el.classList.add('in'));
  }

  // Marquee: a second copy of each track so it loops seamlessly.
  $$('[data-marquee] .track').forEach(track => {
    [...track.children].forEach(card => {
      const copy = card.cloneNode(true);
      copy.setAttribute('aria-hidden', 'true');
      track.appendChild(copy);
    });
  });

  // Feature list: advances when the active item's progress line fills; a click takes over.
  const feat = $('[data-features]');
  if (feat) {
    const items = $$('.feat-item', feat);
    const panels = $$('.feat-panel', feat);
    let current = 0;
    const select = i => {
      current = i;
      items.forEach((item, j) => {
        item.classList.toggle('active', j === i);
        $('button', item).setAttribute('aria-expanded', String(j === i));
      });
      panels.forEach((panel, j) => panel.classList.toggle('active', j === i));
    };
    items.forEach((item, i) => $('button', item).addEventListener('click', () => { feat.classList.add('manual'); select(i); }));
    if (reduce) feat.classList.add('manual');
    feat.addEventListener('animationend', e => {
      if (e.animationName === 'fill' && e.target.classList.contains('feat-prog') && !feat.classList.contains('manual')) {
        select((current + 1) % items.length);
      }
    });
  }

  // Hero demo: the notch opens, the request is typed, the assistant works with the display glow on, then answers.
  const demo = $('[data-demo]');
  if (demo) {
    const screen = $('.screen', demo);
    const notch = $('.notch', demo);
    const inner = $('.notch-inner', notch);
    const field = $('.field-text', notch);
    const work = $('.work', notch);
    const label = $('.work-label', work);
    const trail = $('.trail', work);
    const scenes = Object.fromEntries($$('.scene', notch).map(el => [el.dataset.scene, el]));
    const tabs = $$('.tab', demo);
    const order = tabs.map(t => t.dataset.tab);

    const SCRIPT = {
      ask: {
        request: 'What did I agree with my landlord?',
        work: 'Searching your memory',
        steps: [['search', 'Searched Mail, Notes and Files'], ['doc', 'Read “Re: lease renewal”']],
      },
      draft: {
        request: 'Reply to Sam that Thursday works',
        work: 'Drafting a reply',
        steps: [['chat', 'Read your thread with Sam'], ['cal', 'Checked Thursday in Calendar']],
      },
      act: {
        request: 'Book the 7:40 to Lyon on Friday',
        work: 'Working on it',
        steps: [['cursor', 'Opened the booking site in Safari'], ['search', 'Found the 7:40 on Friday'], ['pen', 'Filled in your name and email']],
      },
      screen: {
        hud: true,
        work: 'Reading the screen',
        steps: [['mail', 'Read the email from Bright Smile Dental']],
        suggest: 'Add “Dentist, Thu 3 pm” to Calendar',
      },
      notify: {
        banner: true,
        noField: true,
        work: 'Deciding whether this needs you',
        steps: [['chat', 'A message from Maya']],
      },
    };

    const TYPE_MS = 42;
    const duration = s =>
      450 + (s.hud ? 1100 : 0) + (s.banner ? 900 : 0) + 350 +
      (s.request ? s.request.length * TYPE_MS + 400 : 0) +
      s.steps.length * 850 + 700 +
      (s.suggest ? s.suggest.length * TYPE_MS : 0) + 4200;

    // The notch's height follows its content.
    const fit = () => { notch.style.height = notch.dataset.state === 'open' ? `${inner.offsetHeight}px` : ''; };
    if ('ResizeObserver' in window) new ResizeObserver(fit).observe(inner);

    let token = 0;
    let current = order[0];

    const type = async (text, alive) => {
      for (let i = 1; i <= text.length; i++) {
        if (!alive()) return false;
        field.textContent = text.slice(0, i);
        await sleep(TYPE_MS * (0.6 + Math.random() * 0.8));
      }
      return true;
    };

    const play = async name => {
      const mine = ++token;
      const alive = () => mine === token;
      const s = SCRIPT[name];
      current = name;
      tabs.forEach(t => t.setAttribute('aria-pressed', String(t.dataset.tab === name)));
      demo.style.setProperty('--dur', `${duration(s)}ms`);

      screen.classList.remove('working', 'hud-on', 'banner-on');
      Object.values(scenes).forEach(el => el.classList.remove('show'));
      work.hidden = true;
      trail.textContent = '';
      field.textContent = '';
      notch.dataset.field = s.noField ? 'off' : 'on';
      notch.dataset.state = 'closed';
      fit();

      if (reduce) {
        notch.dataset.state = 'open';
        field.textContent = s.request || s.suggest || '';
        scenes[name].classList.add('show');
        fit();
        return;
      }

      await sleep(450); if (!alive()) return;
      if (s.hud) {
        screen.classList.add('hud-on');
        await sleep(1100); if (!alive()) return;
        screen.classList.remove('hud-on');
      }
      if (s.banner) {
        screen.classList.add('banner-on');
        await sleep(900); if (!alive()) return;
      }

      notch.dataset.state = 'open';
      fit();
      await sleep(350); if (!alive()) return;

      if (s.request) {
        if (!(await type(s.request, alive))) return;
        await sleep(400); if (!alive()) return;
      }

      label.textContent = s.work;
      work.hidden = false;
      screen.classList.add('working');
      for (const [ic, text] of s.steps) {
        await sleep(850); if (!alive()) return;
        const li = document.createElement('li');
        li.innerHTML = `${icon(ic)}<span></span>`;
        li.lastChild.textContent = text;
        trail.appendChild(li);
      }
      await sleep(700); if (!alive()) return;

      screen.classList.remove('working', 'banner-on');
      work.hidden = true;
      if (s.suggest && !(await type(s.suggest, alive))) return;
      scenes[name].classList.add('show');
    };

    tabs.forEach(t => t.addEventListener('click', () => {
      demo.classList.remove('auto');
      play(t.dataset.tab);
    }));

    // Auto-play: the next scene starts when the selected tab's progress bar fills (it pauses off screen).
    if (!reduce) demo.classList.add('auto');
    demo.addEventListener('animationend', e => {
      if (e.animationName !== 'fill' || !demo.classList.contains('auto')) return;
      play(order[(order.indexOf(current) + 1) % order.length]);
    });

    play(current);
  }
})();
