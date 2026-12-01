use std::{
    sync::{
        Arc, Weak,
        atomic::{AtomicU8, Ordering},
    },
    time::{Duration, Instant},
};

const UNKNOWN: u8 = 255;
pub type ProgressDisplay = (String, Option<u8>);

pub struct Gauge {
    label: String,
    percent: AtomicU8,
}

impl Gauge {
    fn new(label: String, total: Option<u64>) -> Arc<Self> {
        Arc::new(Self {
            label,
            percent: AtomicU8::new(if total.is_some() { 0 } else { UNKNOWN }),
        })
    }

    pub fn update(&self, bytes: u64, total: Option<u64>) {
        if let Some(total) = total.filter(|size| *size != 0) {
            let percent = ((bytes as u128 * 100) / total as u128).min(99) as u8;
            self.percent.store(percent, Ordering::Relaxed);
        }
    }

    pub fn finish(&self) {
        self.percent.store(100, Ordering::Relaxed);
    }

    pub fn display(&self) -> ProgressDisplay {
        let percent = self.percent.load(Ordering::Relaxed);
        (self.label.clone(), (percent != UNKNOWN).then_some(percent))
    }
}

#[derive(Default)]
pub struct Transfers {
    sending: Option<Arc<Gauge>>,
    incoming: Vec<Weak<Gauge>>,
    received: Option<Arc<Gauge>>,
    last_incoming: Option<Instant>,
    incoming_notice: Option<Box<dyn Fn() + Send + Sync>>,
}

impl Transfers {
    pub fn send(&mut self, label: String) -> Arc<Gauge> {
        let gauge = Gauge::new(label, Some(0));
        self.sending = Some(gauge.clone());
        gauge
    }

    pub fn reset_send(&mut self) {
        self.sending = None;
    }

    pub fn receive(&mut self, label: String, total: Option<u64>) -> Arc<Gauge> {
        self.last_incoming = Some(Instant::now());
        self.incoming.retain(|item| item.strong_count() > 0);
        let gauge = Gauge::new(label, total);
        self.incoming.push(Arc::downgrade(&gauge));
        if let Some(notice) = &self.incoming_notice {
            notice();
        }
        gauge
    }

    pub fn on_receiving(&mut self, notice: impl Fn() + Send + Sync + 'static) {
        self.incoming_notice = Some(Box::new(notice));
    }

    pub fn receiving_indicator(&self) -> bool {
        self.incoming.iter().any(|gauge| gauge.strong_count() != 0)
            || self
                .last_incoming
                .is_some_and(|started| started.elapsed() < Duration::from_millis(800))
    }

    pub fn finish_receive(&mut self, label: String) {
        let gauge = Gauge::new(label, Some(0));
        gauge.finish();
        self.received = Some(gauge);
    }

    pub fn snapshot(&self) -> (Option<Arc<Gauge>>, Option<Arc<Gauge>>) {
        let receiving = self.incoming.iter().rev().find_map(Weak::upgrade);
        (
            self.sending.clone(),
            receiving.or_else(|| self.received.clone()),
        )
    }
}
